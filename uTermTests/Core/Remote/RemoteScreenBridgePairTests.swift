import AppKit
import CoreGraphics
import Darwin
import Foundation
@preconcurrency import Network
import os
import XCTest
@testable import uTerm

/// 两台 Mac 一起走：源 Mac 的被控端、目标 Mac 的协调器与窗口代理中心都是生产代码，经本机回环连着；
/// 系统调用、代理进程换成假的。
@MainActor
final class RemoteScreenBridgePairTests: XCTestCase {
    private typealias Event = RemoteScreenBridgePointerEvent

    /// 代理进程的另一头：记下主程序发来的消息，也能装作用户在代理窗上做事。
    private final class FakeProxyProcess: @unchecked Sendable {
        let handle: FileHandle
        private let fd: Int32
        private let frames = OSAllocatedUnfairLock<[(kind: WindowProxyWire.Kind, windowID: UInt32, payload: Data)]>(initialState: [])

        init() {
            var fds: [Int32] = [-1, -1]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            var one: Int32 = 1
            for end in fds { _ = setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
            handle = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
            fd = fds[1]
            Thread { [self] in
                while let frame = WindowProxyWire.readFrame(fd: fd) { frames.withLock { $0.append(frame) } }
                ended.withLock { $0 = true }
            }.start()
        }

        func payloads<T: Decodable>(_ kind: WindowProxyWire.Kind, _ type: T.Type) -> [T] {
            frames.withLock { $0 }.filter { $0.kind == kind }.compactMap { try? JSONDecoder().decode(type, from: $0.payload) }
        }
        func count(_ kind: WindowProxyWire.Kind) -> Int { frames.withLock { $0.filter { $0.kind == kind }.count } }

        func write(_ kind: WindowProxyWire.Kind, _ windowID: UInt32, _ payload: some Encodable) {
            _ = WindowProxyWire.writeFrame(fd: fd, kind: kind, windowID: windowID, payload: (try? JSONEncoder().encode(payload)) ?? Data())
        }
        /// 主程序关了通道（代理进程读到 EOF 就退出）。
        private let ended = OSAllocatedUnfairLock(initialState: false)
        var hasEnded: Bool { ended.withLock { $0 } }
        func exit() { shutdown(fd, SHUT_RDWR) }
    }

    private struct SpawnRefused: Error {}

    @MainActor
    private final class Pair {
        let desktop = FakeDesktopMac()
        let targetDesktop = FakeDesktopMac()
        let source = FakeBridgeSystem(), target = FakeBridgeSystem()
        let injections = InjectionLog()
        let sourceServer: RemoteHostServer, targetServer: RemoteHostServer
        let directory: RemoteMacDirectory
        let store: RemoteScreenBridgeStore
        let hub: RemoteWindowProxyHub
        let coordinator: RemoteScreenBridgeCoordinator
        var proxies: [FakeProxyProcess] = []
        var refusesSpawn = false
        let sourceID = UUID(), targetID = RemoteLocalDevice.id()
        private let defaults: UserDefaults
        private let suite = "com.uozi.uTerm.tests.screenBridge.\(UUID().uuidString)"

        var macID: String { sourceID.uuidString }
        var client: RemoteMacClient { directory.existingClient(macID: macID)! }

        init(allowsPointer: Bool, configure: (Pair) -> Void = { _ in }) async throws {
            RemoteScreenBridgeStore.shared.remove(for: targetID.uuidString)
            defaults = UserDefaults(suiteName: suite)!
            store = RemoteScreenBridgeStore(defaults: defaults, localID: targetID)
            let hostKeys = RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage())
            sourceServer = RemoteHostServer(registry: TerminalSessionRegistry(), identity: hostKeys, localName: "源 Mac",
                                            localID: sourceID, advertises: false, desktopEnvironment: desktop.environment())
            targetServer = RemoteHostServer(registry: TerminalSessionRegistry(),
                                            identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                            localName: "目标 Mac", localID: targetID, advertises: false,
                                            desktopEnvironment: targetDesktop.keptEnvironment())
            let keys = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
            directory = RemoteMacDirectory(identity: keys, defaults: defaults, adoptsRelayAsDefault: false)
            let box = OSAllocatedUnfairLock<Weak>(uncheckedState: Weak())
            let store = store, targetServer = targetServer, target = target
            hub = RemoteWindowProxyHub(bridge: RemoteWindowProxyBridge(
                store: { store }, screens: { target.screens }, server: { targetServer },
                spawnProxy: { _, _, _ in
                    guard let pair = box.withLockUnchecked({ $0.pair }), !pair.refusesSpawn else { throw SpawnRefused() }
                    let process = FakeProxyProcess()
                    pair.proxies.append(process)
                    return (process.handle, 900_001)
                }))
            coordinator = RemoteScreenBridgeCoordinator(store: store, hub: hub, screens: { target.screens })
            box.withLockUnchecked { $0.pair = self }
            configure(self)
            sourceServer.screenBridgeSystem = source.system()
            targetServer.screenBridgeSystem = target.system()
            targetServer.screenBridgeInjector = injections.makeInjector()
            sourceServer.start()
            targetServer.start()
            _ = await until { self.sourceServer.port != nil && self.targetServer.port != nil }
            try sourceServer.trust(RemotePeer(id: targetID, name: "目标 Mac",
                                              publicKey: try keys.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
            try keys.trust(RemotePeer(id: sourceID, name: "源 Mac",
                                      publicKey: try hostKeys.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
            // 源 Mac 在目标 Mac 左边，也就是目标在源的右边。
            store.setConfig(.init(peerEdge: .left, updatedAtMillis: 1000), for: sourceID.uuidString)
            store.setPointerControlAllowed(allowsPointer, for: sourceID.uuidString)
            directory.setDiscovered([sourceID: ("源 Mac", .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: sourceServer.port!)!))])
            source.addWindow(42)
            desktop.windows = [(id: 42, app: "备忘录", title: "清单", bounds: source.windows[42]!.bounds)]
            coordinator.start(directory: directory, server: targetServer)
        }

        struct Weak { weak var pair: Pair? }

        /// 连上、互相同步过了。
        func ready() async -> Bool {
            await until(8) {
                self.sourceServer.screenBridge.configs[self.targetID.uuidString]?.peerEdge == .right
                    && self.directory.existingClient(macID: self.macID)?.state == .connected
                    && self.sourceServer.connections.values.contains { $0.hasScreenBridgeSync }
            }
        }

        var isParked: Bool {
            !RemoteScreenBridgeGeometry.isReachable(source.windows[42]!.bounds, on: source.screens.map(\.frame))
        }

        func lend() async -> Bool {
            source.drag(42, on: sourceServer.screenBridge)
            return await until { self.isParked }
        }

        func startRelay() async -> Bool {
            source.pointer = CGPoint(x: 1511.5, y: 400)
            sourceServer.screenBridge.pointerMoved(to: source.pointer, delta: CGPoint(x: 6, y: 0))
            return await until { self.source.tap?.isCapturing == true }
        }

        func tearDown() {
            coordinator.stop()
            hub.closeAll()
            sourceServer.stop()
            targetServer.stop()
            for id in [targetID, sourceID] { RemoteScreenBridgeStore.shared.remove(for: id.uuidString) }
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        func until(_ timeout: TimeInterval = 4, _ condition: @MainActor () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    private func makePair(allowsPointer: Bool = false, _ configure: (Pair) -> Void = { _ in }) async throws -> Pair {
        let pair = try await Pair(allowsPointer: allowsPointer, configure: configure)
        addTeardownBlock { @MainActor in pair.tearDown() }
        let ready = await pair.ready()
        XCTAssertTrue(ready, "两台连上并同步过布局")
        return pair
    }

    // MARK: - 键鼠授权与往返

    func test_a_peer_without_permission_is_refused_even_if_it_asks_directly() async throws {
        let pair = try await makePair()
        // 不守规矩的源端：不看对端让不让，直接发起、直接塞事件。
        let connection = try XCTUnwrap(pair.sourceServer.connections.values.first)
        connection.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: 0, phase: .pointerRelayStart, projectedFrame: .zero, sequence: 0, relaySession: 3))
        for sequence in 1...5 {
            connection.link.send(RemoteMessage(.screenBridgeDrag, payload: RemoteScreenBridgeRelayWire.encode(
                .init(session: 3, sequence: UInt32(sequence), event: Event(kind: .key, down: true, keyCode: 4)))))
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(pair.injections.types.isEmpty)
        XCTAssertTrue(pair.injections.warps.isEmpty)
        XCTAssertTrue(pair.target.warps.isEmpty)
        XCTAssertFalse(pair.store.isPointerControlAllowed(pair.macID))
    }

    func test_keyboard_and_mouse_reach_the_other_mac_and_come_back_at_the_seam() async throws {
        let pair = try await makePair(allowsPointer: true)
        _ = await pair.until { pair.sourceServer.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        let started = await pair.startRelay()
        XCTAssertTrue(started)
        let tap = try XCTUnwrap(pair.source.tap)
        for _ in 0..<200 { tap.emit(Event(kind: .move, deltaX: 1)) }
        tap.emit(Event(kind: .button, down: true))
        tap.emit(Event(kind: .button, down: false))
        for code in 0..<20 { tap.emit(Event(kind: .key, down: true, keyCode: UInt16(code))); tap.emit(Event(kind: .key, down: false, keyCode: UInt16(code))) }
        let arrived = await pair.until { pair.injections.types.filter { $0 == .keyUp }.count == 20 }
        XCTAssertTrue(arrived)
        let kinds = pair.injections.events
        XCTAssertEqual(kinds.filter { $0.type == .keyDown }.map { $0.getIntegerValueField(.keyboardEventKeycode) }, Array(0..<20))
        XCTAssertEqual(kinds.filter { $0.type == .leftMouseDown }.count, 1)
        XCTAssertEqual(try XCTUnwrap(kinds.first { $0.type == .leftMouseDown }).location.x - pair.injections.warps[0].x, 200, accuracy: 0.5,
                       "合并过的移动一点不少")

        tap.emit(Event(kind: .move, deltaX: -250))
        let back = await pair.until { !tap.isCapturing && pair.source.followsMouse && !pair.source.isCursorHidden }
        XCTAssertTrue(back, "推回接缝就还给源端")
        XCTAssertGreaterThan(try XCTUnwrap(pair.source.warps.last).x, 1400)
    }

    func test_losing_the_link_releases_held_keys_on_the_target_without_any_open_window() async throws {
        let pair = try await makePair(allowsPointer: true)
        _ = await pair.until { pair.sourceServer.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        _ = await pair.startRelay()
        pair.source.tap?.emit(Event(kind: .key, down: true, keyCode: 4))
        _ = await pair.until { pair.injections.types.contains(.keyDown) }
        pair.sourceServer.stop()
        let released = await pair.until { pair.injections.types.contains(.keyUp) }
        XCTAssertTrue(released)
    }

    func test_withdrawing_permission_or_losing_accessibility_stops_the_takeover() async throws {
        let pair = try await makePair(allowsPointer: true)
        _ = await pair.until { pair.sourceServer.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        _ = await pair.startRelay()
        let mac = try XCTUnwrap(pair.directory.mac(id: pair.macID))
        pair.coordinator.setPointerControlAllowed(false, for: mac)
        let stopped = await pair.until { pair.source.tap?.isCapturing == false }
        XCTAssertTrue(stopped)
        let count = pair.injections.types.count
        pair.source.taps[0].emit(Event(kind: .key, down: true, keyCode: 4))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pair.injections.types.count, count)
    }

    // MARK: - 窗口

    func test_a_window_that_cannot_be_opened_on_the_target_goes_home() async throws {
        let pair = try await makePair { $0.refusesSpawn = true }
        pair.source.drag(42, on: pair.sourceServer.screenBridge)
        let returned = await pair.until {
            pair.source.parked.contains(42) && !pair.source.placed.isEmpty && !pair.isParked
        }
        XCTAssertTrue(returned, "开窗失败要立刻把已停泊的窗口送回原位，不等它自己的 30 秒兜底")
    }

    func test_a_lent_window_goes_home_when_its_proxy_dies() async throws {
        let pair = try await makePair()
        let lent = await pair.lend()
        XCTAssertTrue(lent)
        let landed = await pair.until { pair.proxies.first?.payloads(.seamPlacement, WindowProxyWire.SeamPlacementDTO.self).contains { $0.animateSettle } == true }
        XCTAssertTrue(landed, "代理窗落位")
        XCTAssertTrue(pair.isParked)
        XCTAssertEqual(pair.proxies[0].payloads(.seamConfig, WindowProxyWire.SeamConfigDTO.self).last?.bridgedEdge, "left")
        pair.proxies[0].exit()
        let home = await pair.until { !pair.isParked }
        XCTAssertTrue(home)

        // 再借一次照样回得来。
        // 刚还回来的头三百多毫秒在复核置顶，这时不接新的拖动。
        try await Task.sleep(for: .milliseconds(600))
        let again = await pair.lend()
        XCTAssertTrue(again, "再借一次")
        _ = await pair.until { pair.proxies.count == 2 && pair.proxies[1].count(.seamPlacement) > 0 }
        pair.proxies.last?.exit()
        let homeAgain = await pair.until { !pair.isParked }
        XCTAssertTrue(homeAgain, "第二次也回得来")
    }

    func test_an_ordinary_proxy_window_is_left_alone_by_the_bridge() async throws {
        let pair = try await makePair()
        let opened = await pair.hub.openProxy(
            RemoteDesktopWindowSummary(id: 42, app: "备忘录", title: "清单", width: 600, height: 400),
            macID: pair.macID, directory: pair.directory, onBringBack: { _ in })
        XCTAssertTrue(opened)
        let proxy = try XCTUnwrap(pair.proxies.first)
        // 源 Mac 上有人把这扇窗拖近接缝又拉开。
        pair.source.drag(42, on: pair.sourceServer.screenBridge, push: 1, release: false)
        pair.sourceServer.screenBridge.pointerDragged(to: CGPoint(x: 1511.5, y: 212), delta: CGPoint(x: -2000, y: 0))
        pair.source.windows[42]?.bounds = CGRect(x: 400, y: 200, width: 600, height: 400)
        pair.sourceServer.screenBridge.pointerReleased()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(proxy.count(.seamPlacement), 0, "用户自己开的窗口不挪、不藏")
        XCTAssertEqual(proxy.count(.closeWindow), 0)

        // 用户把普通代理窗拖出屏幕边缘：源 Mac 的真窗口不跟着动。
        let before = pair.source.windows[42]?.bounds
        for phase in ["peek", "cancel"] {
            proxy.write(.seamReturnDrag, 42, WindowProxyWire.SeamReturnDragDTO(
                phase: phase, projectedFrameOnHome: CGRect(x: 1400, y: 100, width: 600, height: 400), sequence: 1))
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pair.source.windows[42]?.bounds, before)
        XCTAssertEqual(proxy.payloads(.seamConfig, WindowProxyWire.SeamConfigDTO.self).filter { $0.bridgedEdge != nil }.count, 0)
    }

    func test_switching_the_bridge_off_on_either_mac_sends_windows_home() async throws {
        let pair = try await makePair()
        _ = await pair.lend()
        _ = await pair.until { pair.proxies.first?.count(.seamPlacement) ?? 0 > 0 }
        let mac = try XCTUnwrap(pair.directory.mac(id: pair.macID))
        pair.coordinator.setEnabled(false, for: mac)
        let home = await pair.until { !pair.isParked }
        XCTAssertTrue(home)
        let closed = await pair.until { pair.proxies[0].hasEnded }
        XCTAssertTrue(closed, "目标 Mac 上的代理窗也关了")
        XCTAssertEqual(pair.sourceServer.screenBridge.configs[pair.targetID.uuidString]?.isActive, false)
        XCTAssertEqual(pair.sourceServer.screenBridge.configs[pair.targetID.uuidString]?.enabled, true, "对端关掉不改本机的开关")
        pair.coordinator.setEnabled(true, for: mac)
        let resumed = await pair.until { pair.sourceServer.screenBridge.configs[pair.targetID.uuidString]?.isActive == true }
        XCTAssertTrue(resumed, "重新打开后恢复")
    }

    func test_clicking_or_pressing_key_over_screen_bridge_dismisses_target_curtain_and_returns_control() async throws {
        let pair = try await makePair(allowsPointer: true)
        _ = await pair.until { pair.sourceServer.connections.values.contains { $0.screenBridgeAcceptsPointer } }

        // 目标 Mac 已被远端免密解锁并盖上隐私幕帘。
        pair.targetDesktop.screen.locked = false
        pair.targetDesktop.screen.setCurtain(true)
        pair.targetServer.registerCurtainHolder(UUID(), unlocked: true)
        pair.injections.isCurtained = true
        let targetScreen = pair.targetDesktop.screen
        let injections = pair.injections
        pair.injections.onCurtainUnlock = {
            injections.isCurtained = false
            DispatchQueue.main.async {
                MainActor.assumeIsolated { targetScreen.fireLocalRelease() }
            }
        }

        let started = await pair.startRelay()
        XCTAssertTrue(started)
        let tap = try XCTUnwrap(pair.source.tap)

        // 只移动鼠标不穿透幕帘，也不解除幕帘。
        for _ in 0..<10 { tap.emit(Event(kind: .move, deltaX: 4)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(pair.injections.events.isEmpty, "移动不穿透幕帘")
        XCTAssertTrue(pair.targetDesktop.screen.isCurtained, "仅移动鼠标不解除幕帘")

        // 在幕帘上按下 Esc（或点击鼠标）：零穿透、立即锁屏撤幕帘，并把键鼠还给源 Mac。
        tap.emit(Event(kind: .key, down: true, keyCode: 0x35))
        let dismissed = await pair.until {
            !pair.targetDesktop.screen.isCurtained
                && pair.targetDesktop.screen.locked
                && pair.source.tap?.isCapturing == false
        }
        XCTAssertTrue(dismissed, "跨屏按键应立即解除目标 Mac 幕帘、锁屏并释放源 Mac 键鼠")
        XCTAssertTrue(pair.injections.events.isEmpty, "触发解除的按键不能穿透进底层 App")
    }
}

private extension FakeDesktopMac {
    /// 环境里的闭包只弱引用假 Mac：让环境自己留着它。
    func keptEnvironment() -> RemoteDesktopEnvironment {
        var environment = environment()
        let mac = self
        environment.isEnabled = { mac.enabled }
        environment.canPostEvents = { mac.canControl }
        return environment
    }
}
