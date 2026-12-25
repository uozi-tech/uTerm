import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Network
import os
import XCTest
@testable import uTerm

/// 假的「系统」：窗口、指针、键鼠都只在内存里，不动这台 Mac 的任何东西。
@MainActor
final class FakeBridgeSystem {
    static let screen = RemoteScreenBounds(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                           visibleFrame: CGRect(x: 0, y: 32, width: 1512, height: 900))

    var screens = [FakeBridgeSystem.screen]
    var pointer = CGPoint(x: 700, y: 400)
    var leftButtonDown = false
    /// 锁着屏 / 切走了用户。`goAway()` 是那一刻的通知。
    var isSessionAway = false
    private let watchers = NSHashTable<SessionWatcher>.weakObjects()
    /// 停泊、停泊中改尺寸要多久。
    var parkDelay: Duration = .zero
    var resizeDelay: Duration = .zero
    private(set) var resizes = 0
    private(set) var parksStarted = 0
    var windows: [UInt32: RemoteDesktopWindows.Entry] = [:]
    /// 放窗口一律不成（锁着屏）。
    var refusesPlacement = false
    var handoffDeadline: Duration = .seconds(30)
    var relayReplyDeadline: Duration = .seconds(5)
    var relayAckDeadline: Duration = .seconds(5)
    var relayKeepaliveInterval: Duration? = nil
    var tapStarts = true
    /// 拖放剪贴板：系统的拖放一开始就换版本号。
    var dragChange = 7
    var dragTypes: [String] = []
    var isLeftHeld = true
    var dropDeadline: Duration = .seconds(5)
    private(set) var catchers: [FakeDropCatcher] = []

    private(set) var parked: [UInt32] = []
    private(set) var placed: [(id: UInt32, frame: CGRect)] = []
    private(set) var placedNow: [UInt32: CGRect] = [:]
    private(set) var warps: [CGPoint] = []
    private(set) var followsMouse = true
    private(set) var notices: [String] = []
    private(set) var taps: [FakeRelayTap] = []
    /// 窗口过去之后截着本机拖动的。
    private(set) var holds: [FakeRelayTap] = []
    private(set) var heldLocations: [CGPoint] = []
    private(set) var dragRetreats: [(from: CGPoint, to: CGPoint, mouseEventNumber: Int64?)] = []
    var holdStarts = true
    private(set) var isCursorHidden = false
    private(set) var listQueries = 0
    private(set) var windowQueries = 0
    /// 提到最前的次数；`peekRaises` 是露头时不激活 App 的提层次；`isTopmost` 是系统报的「它在不在最前」。
    let raises = OSAllocatedUnfairLock(initialState: 0)
    let peekRaises = OSAllocatedUnfairLock(initialState: 0)
    let prewarmedWindows = OSAllocatedUnfairLock<[UInt32]>(initialState: [])
    let isTopmost = OSAllocatedUnfairLock(initialState: true)
    let defaults: UserDefaults
    private let suite = "com.uozi.uTerm.tests.screenBridge.\(UUID().uuidString)"

    var tap: FakeRelayTap? { taps.last }
    var ledger: RemoteScreenBridgeLedger { RemoteScreenBridgeLedger(defaults: defaults) }

    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

    func addWindow(_ id: UInt32, _ bounds: CGRect = CGRect(x: 400, y: 200, width: 600, height: 400), app: String = "备忘录") {
        windows[id] = .init(id: id, pid: 900_000, app: app, title: "清单", bounds: bounds, layer: 0, alpha: 1)
    }

    private final class SessionWatcher {
        let onAway: @MainActor () -> Void
        init(_ onAway: @escaping @MainActor () -> Void) { self.onAway = onAway }
    }

    func goAway() {
        isSessionAway = true
        for watcher in watchers.allObjects { watcher.onAway() }
    }

    func resetCounts() { (listQueries, windowQueries) = (0, 0) }

    func system() -> RemoteScreenBridgeHostSystem {
        RemoteScreenBridgeHostSystem(
            screens: { self.screens },
            pointer: { self.pointer },
            pressedButtons: { self.leftButtonDown ? 1 : 0 },
            isSessionAway: { self.isSessionAway },
            watchSession: { onAway in
                let watcher = SessionWatcher(onAway)
                self.watchers.add(watcher)
                return watcher
            },
            onScreenWindows: { self.listQueries += 1; return self.windows.values.sorted { $0.id < $1.id } },
            window: { self.windowQueries += 1; return self.windows[$0] },
            park: { id, edge in
                guard let window = self.windows[id], let frame = RemoteScreenBridgeGeometry.parkedFrame(
                    windowSize: window.bounds.size, screens: self.screens.map(\.frame), avoiding: edge) else { return false }
                self.parksStarted += 1
                if self.parkDelay > .zero { try? await Task.sleep(for: self.parkDelay) }
                self.windows[id]?.bounds = frame
                self.parked.append(id)
                return true
            },
            resizeParked: { id, size, edge in
                self.resizes += 1
                if self.resizeDelay > .zero { try? await Task.sleep(for: self.resizeDelay) }
                guard self.windows[id] != nil, let frame = RemoteScreenBridgeGeometry.parkedFrame(
                    windowSize: size, screens: self.screens.map(\.frame), avoiding: edge) else { return nil }
                self.windows[id]?.bounds = frame
                return frame
            },
            place: { id, frame, _ in
                guard !self.refusesPlacement, self.windows[id] != nil else { return false }
                self.windows[id]?.bounds = frame
                self.placed.append((id, frame))
                return true
            },
            placeNow: { windows, _ in
                guard !self.refusesPlacement else { return [] }
                for (id, frame) in windows {
                    self.windows[id]?.bounds = frame
                    self.placedNow[id] = frame
                }
                return Set(windows.keys)
            },
            raise: { [raises] _ in raises.withLock { $0 += 1 }; return true },
            raiseWithoutActivating: { [peekRaises] _ in peekRaises.withLock { $0 += 1 }; return true },
            prewarmWindow: { [prewarmedWindows] id in prewarmedWindows.withLock { $0.append(id) } },
            isTopmost: { [isTopmost] _ in isTopmost.withLock { $0 } },
            yieldFocus: { _, _, _ in },
            keepActive: { _ in },
            // 和系统一样：挪指针会让它重新跟着鼠标。
            warpPointer: { self.warps.append($0); self.followsMouse = true },
            setPointerFollowsMouse: { self.followsMouse = $0 },
            cursorHider: RemoteScreenBridgeGlobalCursorHider { self.isCursorHidden = $0 },
            holdDrag: { heldAt, onMove in
                self.heldLocations.append(heldAt)
                let hold = FakeRelayTap(starts: self.holdStarts, onEvent: { onMove(CGPoint(x: $0.deltaX, y: $0.deltaY)) }, onEscape: {})
                self.holds.append(hold)
                return hold.start() ? hold : nil
            },
            retreatWindowDrag: { from, to, mouseEventNumber in
                self.dragRetreats.append((from: from, to: to, mouseEventNumber: mouseEventNumber))
            },
            makeTap: { onEvent, onEscape in
                let tap = FakeRelayTap(starts: self.tapStarts, onEvent: onEvent, onEscape: onEscape)
                self.taps.append(tap)
                return tap
            },
            notify: { message, _ in self.notices.append(message) },
            ledger: ledger,
            watchesInput: false,
            handoffDeadline: handoffDeadline,
            relayReplyDeadline: relayReplyDeadline,
            relayAckDeadline: relayAckDeadline,
            dragChange: { self.dragChange },
            dragTypes: { self.dragTypes },
            isLeftButtonHeld: { self.isLeftHeld },
            makeDropCatcher: { _, onEvent in
                let catcher = FakeDropCatcher(onEvent)
                self.catchers.append(catcher)
                return catcher
            },
            dropDeadline: dropDeadline,
            relayKeepaliveInterval: relayKeepaliveInterval)
    }

    /// 像用户那样抓住窗口标题栏往右拖过屏幕边缘、再推 `push` 点。`release` 为 false 时手还没松开。
    func drag(_ id: UInt32, on controller: RemoteScreenBridgeHostController, push: CGFloat = 300, release: Bool = true,
              mouseEventNumber: Int64? = nil) {
        let bounds = windows[id]!.bounds
        let start = CGPoint(x: bounds.midX, y: bounds.minY + 12)
        pointer = start
        leftButtonDown = true
        controller.pointerPressed(at: start, mouseEventNumber: mouseEventNumber)
        let edge = CGPoint(x: screens[0].frame.maxX - 0.5, y: start.y)
        for target in [CGPoint(x: start.x + 5, y: start.y), edge] {
            let delta = CGPoint(x: target.x - pointer.x, y: 0)
            windows[id]?.bounds.origin.x += delta.x
            pointer = target
            controller.pointerDragged(to: target, delta: delta)
        }
        controller.pointerDragged(to: edge, delta: CGPoint(x: push, y: 0))
        if release {
            leftButtonDown = false
            controller.pointerReleased()
        }
    }
}

/// 接本机拖放的假面板：测试说系统什么时候认了它、什么时候放下。
@MainActor
final class FakeDropCatcher: RemoteScreenBridgeDropCatching {
    let send: @MainActor (RemoteScreenBridgeDropEvent) -> Void
    private(set) var isArmed = false
    private(set) var isCancelled = false
    init(_ send: @escaping @MainActor (RemoteScreenBridgeDropEvent) -> Void) { self.send = send }
    func arm() { isArmed = true }
    func cancel() { isCancelled = true }
    func drop(_ content: RemoteBridgedDrag?) {
        send(.taken)
        send(.content(content))
    }
}

/// 不吞输入的假 tap；测试拿 `emit` 当作用户在动键鼠。
nonisolated final class FakeRelayTap: RemoteScreenBridgeRelayTapping, @unchecked Sendable {
    private let starts: Bool
    private let onEvent: @Sendable (RemoteScreenBridgePointerEvent) -> Void
    private let onEscape: @Sendable () -> Void
    private let running = OSAllocatedUnfairLock(initialState: false)

    init(starts: Bool, onEvent: @escaping @Sendable (RemoteScreenBridgePointerEvent) -> Void, onEscape: @escaping @Sendable () -> Void) {
        self.starts = starts
        self.onEvent = onEvent
        self.onEscape = onEscape
    }

    /// 本机键鼠此刻归对端用。
    var isCapturing: Bool { running.withLock { $0 } }
    func start() -> Bool {
        running.withLock { $0 = starts }
        return starts
    }
    func stop() { running.withLock { $0 = false } }
    /// 左键带着过去的。
    private let held = OSAllocatedUnfairLock(initialState: false)
    var holdsLeft: Bool { held.withLock { $0 } }
    func holdLeftButton() { held.withLock { $0 = true } }
    func letGo() { stop() }
    func emit(_ event: RemoteScreenBridgePointerEvent) { if isCapturing { onEvent(event) } }
    func escape() { onEscape() }
}

/// 记下注入了什么，不真的注入。
nonisolated final class InjectionLog: @unchecked Sendable {
    private struct State {
        var events: [CGEvent] = []
        var warps: [CGPoint] = []
        var allowed = true
        var isCurtained = false
        var curtainUnlocks = 0
        var onCurtainUnlock: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var types: [CGEventType] { state.withLockUnchecked { $0.events.map(\.type) } }
    var events: [CGEvent] { state.withLockUnchecked { $0.events } }
    var warps: [CGPoint] { state.withLockUnchecked { $0.warps } }
    var allowed: Bool {
        get { state.withLockUnchecked { $0.allowed } }
        set { state.withLockUnchecked { $0.allowed = newValue } }
    }
    var isCurtained: Bool {
        get { state.withLockUnchecked { $0.isCurtained } }
        set { state.withLockUnchecked { $0.isCurtained = newValue } }
    }
    var curtainUnlocks: Int { state.withLockUnchecked { $0.curtainUnlocks } }
    var onCurtainUnlock: (@Sendable () -> Void)? {
        get { state.withLockUnchecked { $0.onCurtainUnlock } }
        set { state.withLockUnchecked { $0.onCurtainUnlock = newValue } }
    }

    private func recordCurtainUnlock() {
        let handler = state.withLockUnchecked { state -> (@Sendable () -> Void)? in
            state.curtainUnlocks += 1
            return state.onCurtainUnlock
        }
        handler?()
    }

    func makeInjector() -> RemoteScreenBridgeRelayInjector {
        RemoteScreenBridgeRelayInjector(
            post: { event in self.state.withLockUnchecked { $0.events.append(event) } },
            warp: { point in self.state.withLockUnchecked { $0.warps.append(point) } },
            canPost: { self.allowed },
            isCurtained: { self.isCurtained },
            onCurtainUnlock: { self.recordCurtainUnlock() })
    }
}

/// 主控端那头只有一条裸连接：看被控端（源 Mac）发了什么，也能发任意消息过去。
@MainActor
final class BridgeHostRig {
    let desktop = FakeDesktopMac()
    let system = FakeBridgeSystem()
    let injections = InjectionLog()
    let server: RemoteHostServer
    let client: RemoteMacClient
    private(set) var received: [RemoteScreenBridgeDragEvent] = []
    let peerID = RemoteLocalDevice.id()
    private let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())

    var controller: RemoteScreenBridgeHostController { server.screenBridge }

    /// `peerLacks`：装作对端是旧版本，不认得这些能力。
    init(peerLacks: Set<String> = [], configure: (FakeBridgeSystem) -> Void = { _ in }) async throws {
        RemoteScreenBridgeStore.shared.remove(for: peerID.uuidString)
        configure(system)
        server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                  identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                  localName: "源 Mac", localID: UUID(), advertises: false,
                                  desktopEnvironment: desktop.environment())
        server.screenBridgeSystem = system.system()
        server.screenBridgeInjector = injections.makeInjector()
        server.start()
        let deadline = Date().addingTimeInterval(5)
        while server.port == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try server.trust(RemotePeer(id: peerID, name: "目标 Mac",
                                    publicKey: try identity.localIdentity().publicKey.rawRepresentation, pairedAt: Date()))
        client = RemoteMacClient(macName: "源 Mac",
                                 endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                 identity: identity)
        client.participatesInRDMA = false
        client.localFeatures.removeAll(where: peerLacks.contains)
        client.onScreenBridgeDrag = { [weak self] in self?.received.append($0) }
        await client.connect()
    }

    /// 目标 Mac 在源 Mac 右边。
    func sync(enabled: Bool = true, acceptsPointer: Bool? = nil) async {
        client.sendScreenBridgeSync(RemoteScreenBridgeSync(
            enabled: enabled, peerEdge: .left, alignmentOffset: 0, seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: CGRect(x: 0, y: 32, width: 1512, height: 900), updatedAtMillis: 1000, acceptsPointer: acceptsPointer))
        _ = await until { self.controller.configs[self.peerID.uuidString]?.isActive == enabled }
    }

    /// 第二条连接：设备组探针、网络诊断都会这样再连一条。
    func connectProbe() async -> RemoteMacClient {
        let probe = RemoteMacClient(macName: "源 Mac",
                                    endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!),
                                    identity: identity)
        probe.participatesInRDMA = false
        await probe.connect(quietly: true)
        return probe
    }

    func send(_ phase: RemoteScreenBridgeDragEvent.Phase, window: UInt32 = 0, frame: CGRect = .zero, sequence: UInt64 = 0,
              session: UInt32? = nil, refusal: RemoteScreenBridgeRelayRefusal? = nil) {
        client.sendScreenBridgeDrag(RemoteScreenBridgeDragEvent(
            windowID: window, phase: phase, projectedFrame: frame, sequence: sequence, relaySession: session,
            relayRefusal: refusal?.rawValue))
    }

    /// 发一条没经过发送端检查的消息。
    func sendRaw(_ kind: RemoteMessage.Kind, _ json: String) { client.link?.send(RemoteMessage(kind, payload: Data(json.utf8))) }

    func events(_ phase: RemoteScreenBridgeDragEvent.Phase) -> [RemoteScreenBridgeDragEvent] { received.filter { $0.phase == phase } }

    /// 等一会儿，给「不该发生的事」发生的机会。
    func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    func tearDown() {
        client.disconnect()
        server.stop()
        RemoteScreenBridgeStore.shared.remove(for: peerID.uuidString)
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
