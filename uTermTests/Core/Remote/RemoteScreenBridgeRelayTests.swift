import AppKit
import CoreGraphics
import Foundation
import os
import XCTest
@testable import uTerm

/// 跨屏键鼠中继不碰网络的那几段：线格式、源端出口、目标端坐标、注入器，以及配置存储。
@MainActor
final class RemoteScreenBridgeRelayTests: XCTestCase {
    private typealias Wire = RemoteScreenBridgeRelayWire
    private typealias Event = RemoteScreenBridgePointerEvent

    private func makeStore(localID: UUID) -> RemoteScreenBridgeStore {
        let suite = "com.uozi.uTerm.tests.screenBridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return RemoteScreenBridgeStore(defaults: defaults, localID: localID)
    }

    private func sync(from store: RemoteScreenBridgeStore, to peer: UUID, reply: Bool = false) -> RemoteScreenBridgeSync {
        let config = store.config(for: peer.uuidString)
        return RemoteScreenBridgeSync(
            enabled: config.enabled, peerEdge: config.peerEdge, alignmentOffset: config.alignmentOffset,
            seamScreenWidth: 1512, seamScreenHeight: 982, seamVisibleRect: CGRect(x: 0, y: 32, width: 1512, height: 950),
            updatedAtMillis: config.updatedAtMillis, isGeometryReply: reply,
            acceptsPointer: store.isPointerControlAllowed(peer.uuidString))
    }

    // MARK: - 线格式

    func test_every_kind_survives_the_wire_and_moves_stay_small() throws {
        let events = [
            Event(kind: .move, deltaX: -12.5, deltaY: 4.25, modifiersRaw: 0x100),
            Event(kind: .button, deltaX: 1, button: 2, down: true, clickCount: 2, modifiersRaw: 0x100),
            Event(kind: .scroll, scrollDX: -2, scrollDY: 18.5, scrollPhaseRaw: 4, scrollMomentumRaw: 2, scrollPrecise: false),
            Event(kind: .key, down: true, modifiersRaw: 0x100000, keyCode: 51, isRepeat: true),
            Event(kind: .flags, modifiersRaw: 0x100000, keyCode: 55),
        ]
        for (index, event) in events.enumerated() {
            let packet = Wire.Packet(session: 0xDEAD_BEEF, sequence: UInt32(index), wantsAck: index % 2 == 0, event: event)
            let data = Wire.encode(packet)
            XCTAssertTrue(Wire.isRelay(data))
            XCTAssertEqual(Wire.decode(data), packet)
            let injection = try XCTUnwrap(Wire.decodeInjection(Wire.encodeInjection(point: CGPoint(x: -300.5, y: 40), event: event)))
            XCTAssertEqual(injection.point, CGPoint(x: -300.5, y: 40))
            XCTAssertEqual(injection.event, event)
            XCTAssertNil(Wire.decode(data.dropLast()), "短了一截的不认")
        }
        XCTAssertFalse(Wire.isRelay(Data(#"{"phase":"peek"}"#.utf8)))
        XCTAssertLessThanOrEqual(Wire.encode(.init(session: 1, sequence: 1, event: events[0])).count, 24)
    }

    /// 对端发来的数值一个都不信：以前 `Int(1e300)` 会让远控进程当场退出，那台 Mac 上所有远程会话一起断。
    func test_hostile_numbers_are_refused_or_clamped_before_they_reach_the_injector() throws {
        let log = InjectionLog()
        let injector = log.makeInjector()
        XCTAssertTrue(injector.begin(at: .zero))
        for bad in [Double.nan, .infinity, 1e300, -1e300] {
            for event in [Event(kind: .move, deltaX: bad), Event(kind: .scroll, scrollDY: bad), Event(kind: .button, deltaY: bad, down: true)] {
                injector.deliver(Wire.encodeInjection(point: CGPoint(x: bad, y: 1), event: event))
                injector.deliver(Wire.encodeInjection(point: .zero, event: event))
            }
        }
        injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .button, button: 200, down: true)))
        injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .button, button: 0, down: true, clickCount: 250)))
        XCTAssertEqual(log.events.last?.getIntegerValueField(.mouseEventClickState), 16)
        XCTAssertFalse(log.types.contains(.otherMouseDown), "没有 200 号鼠标键")

        let drag = RemoteScreenBridgeDragEvent(windowID: 1, phase: .peek, projectedFrame: CGRect(x: 1e300, y: 0, width: -5, height: 1e300), sequence: 1)
        XCTAssertEqual(drag.sanitized()?.projectedFrame, CGRect(x: 100_000, y: 0, width: 0, height: 20_000))
        XCTAssertNil(RemoteScreenBridgeDragEvent(windowID: 1, phase: .peek, projectedFrame: CGRect(x: Double.nan, y: 0, width: 1, height: 1),
                                                 sequence: 1).sanitized())
    }

    // MARK: - 源端出口

    /// 记下交给链路的包；`release` 表示链路接走了一条移动。
    private final class LinkStub: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<([Wire.Packet], [@Sendable () -> Void])>(uncheckedState: ([], []))
        var packets: [Wire.Packet] { state.withLockUnchecked { $0.0 } }
        func take(_ payload: Data, _ done: @escaping @Sendable () -> Void) {
            state.withLockUnchecked { $0.0.append(Wire.decode(payload)!); $0.1.append(done) }
        }
        func release() { for done in state.withLockUnchecked({ s in defer { s.1 = [] }; return s.1 }) { done() } }
    }

    func test_moves_merge_behind_a_slow_link_while_clicks_and_keys_all_go_through_in_order() {
        let link = LinkStub()
        let outbox = RemoteScreenBridgeRelayOutbox(session: 9, transmit: { link.take($0, $1) }, onSilent: {})
        for _ in 0..<100 { outbox.send(Event(kind: .move, deltaX: 1)) }
        XCTAssertEqual(link.packets.count, 2, "链路没接走时移动不排队")
        outbox.send(Event(kind: .button, down: true))
        outbox.send(Event(kind: .key, down: true, keyCode: 4))
        outbox.send(Event(kind: .key, down: false, keyCode: 4))
        for _ in 0..<50 { outbox.send(Event(kind: .move, deltaX: 1)) }
        outbox.send(Event(kind: .button, down: false))
        link.release()
        let packets = link.packets
        XCTAssertEqual(packets.map(\.event.kind).filter { $0 != .move }, [.button, .key, .key, .button])
        XCTAssertEqual(packets.map(\.sequence), Array(1...UInt32(packets.count)))
        let press = packets.firstIndex { $0.event.kind == .button }!
        XCTAssertEqual(packets[..<press].reduce(0) { $0 + $1.event.deltaX }, 100, "按下之前的移动都在它前面到")
        XCTAssertEqual(packets.reduce(0) { $0 + $1.event.deltaX }, 150, "合并不丢位移")
    }

    func test_a_silent_peer_gives_the_keyboard_and_mouse_back_and_a_live_one_keeps_them() async {
        let link = LinkStub()
        let silent = expectation(description: "放开")
        let dead = RemoteScreenBridgeRelayOutbox(session: 1, ackDeadline: .milliseconds(80), transmit: { link.take($0, $1) },
                                                 onSilent: { silent.fulfill() })
        dead.send(Event(kind: .move, deltaX: 1))
        await fulfillment(of: [silent], timeout: 2)

        let wrong = OSAllocatedUnfairLock(initialState: false)
        let alive = RemoteScreenBridgeRelayOutbox(session: 2, ackDeadline: .milliseconds(80), transmit: { link.take($0, $1) },
                                                  onSilent: { wrong.withLock { $0 = true } })
        alive.send(Event(kind: .move, deltaX: 1))
        let asked = link.packets.last!
        XCTAssertTrue(asked.wantsAck)
        alive.acknowledge(asked.sequence)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(wrong.withLock { $0 })
    }

    /// 接管之前就按下的，松开要给本机；接管之后按下的，按下和松开都给对端。
    func test_releases_of_buttons_and_keys_pressed_before_the_takeover_stay_on_this_mac() throws {
        let forwarded = OSAllocatedUnfairLock<[Event]>(initialState: [])
        let tap = RemoteScreenBridgeEventTap(onEvent: { event in forwarded.withLock { $0.append(event) } }, onEscape: {})
        func mouse(_ type: CGEventType) throws -> Bool {
            tap.captures(type, try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left)))
        }
        func key(_ code: UInt16, down: Bool, repeats: Bool = false) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
            event.setIntegerValueField(.keyboardEventAutorepeat, value: repeats ? 1 : 0)
            return tap.captures(event.type, event)
        }
        func modifier(_ code: UInt16, _ flags: CGEventFlags) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            event.type = .flagsChanged
            event.flags = flags
            return tap.captures(.flagsChanged, event)
        }
        XCTAssertFalse(try mouse(.leftMouseUp), "本机 App 还等着这一下松开")
        XCTAssertFalse(try key(4, down: true, repeats: true))
        XCTAssertFalse(try key(4, down: false))
        XCTAssertTrue(forwarded.withLock { $0.isEmpty }, "对端没见过按下，也就不用知道松开")

        XCTAssertTrue(try mouse(.leftMouseDown))
        XCTAssertTrue(try mouse(.leftMouseUp))
        XCTAssertTrue(try key(4, down: true))
        XCTAssertTrue(try key(4, down: true, repeats: true))
        XCTAssertTrue(try key(4, down: false))
        XCTAssertEqual(forwarded.withLock { $0.map(\.kind) }, [.button, .button, .key, .key, .key])

        XCTAssertFalse(try modifier(0x38, []), "接管前按着的 ⇧ 松开：本机要知道，不然它一直当 ⇧ 按着")
        XCTAssertEqual(forwarded.withLock { $0.last?.kind }, .flags, "对端带着这个修饰键，也要知道")
        XCTAssertTrue(try modifier(0x37, .maskCommand))
        XCTAssertTrue(try modifier(0x37, []))
    }

    func test_session_watch_fires_for_lock_sleep_and_user_switch_and_stops_when_released() {
        let workspace = NotificationCenter(), distributed = NotificationCenter()
        var fired = 0
        var watch: RemoteScreenBridgeSessionWatch? = .init(workspace: workspace, distributed: distributed) { fired += 1 }
        distributed.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(fired, 3)
        XCTAssertNotNil(watch)
        watch = nil
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(fired, 3)
    }

    // MARK: - 逐事件入口

    /// 2026-12-22 真机闪退：锁里直接放闭包，每取一次多包一层，几万个鼠标事件之后一释放就栈溢出，之前还越来越卡。
    func test_tens_of_thousands_of_events_do_not_pile_up_behind_the_handler() throws {
        let client = RemoteMacClient(macName: "Mac", endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let handler = client.screenBridgeRelay
        handler.withLock { $0 = .init(receive: { _ in }) }
        let done = expectation(description: "释放完了")
        let elapsed = OSAllocatedUnfairLock<[Duration]>(initialState: [])
        let thread = Thread {
            for _ in 0..<2 {
                let start = ContinuousClock.now
                for _ in 0..<20_000 { handler.withLock { $0 }?.receive(Data()) }
                elapsed.withLock { $0.append(ContinuousClock.now - start) }
            }
            handler.withLock { $0 = nil }
            done.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        wait(for: [done], timeout: 30)
        let rounds = elapsed.withLock { $0 }
        XCTAssertLessThan(rounds[1], .seconds(1), "4 万个事件之后每个仍是微秒级（出问题时这一轮要 6 秒以上）")
    }

    // MARK: - 目标端

    func test_receiver_tracks_the_pointer_ignores_other_sessions_and_hands_back_at_the_seam() {
        let injected = OSAllocatedUnfairLock<[(CGPoint, UInt32?)]>(initialState: [])
        let exits = OSAllocatedUnfairLock<[CGPoint]>(initialState: [])
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let receiver = RemoteScreenBridgePointerReceiver(
            session: 5, geometry: .init(seamEdge: .left, seamFrame: screen, peerSize: CGSize(width: 1000, height: 800),
                                        alignmentOffset: 0, screens: [screen]),
            cursor: CGPoint(x: 10, y: 100),
            inject: { payload, ack in injected.withLock { $0.append((Wire.decodeInjection(payload)!.point, ack)) } },
            onExit: { point in exits.withLock { $0.append(point) } })
        func send(_ sequence: UInt32, _ event: Event, session: UInt32 = 5, ack: Bool = false) {
            receiver.receive(Wire.encode(.init(session: session, sequence: sequence, wantsAck: ack, event: event)))
        }
        send(1, Event(kind: .move, deltaX: 20))
        send(1, Event(kind: .move, deltaX: 20))
        send(2, Event(kind: .move, deltaX: 20), session: 4)
        send(3, Event(kind: .button, down: true), ack: true)
        send(4, Event(kind: .move, deltaX: -500))
        XCTAssertTrue(exits.withLock { $0.isEmpty }, "按着键拖到边上不交还")
        send(5, Event(kind: .button, down: false))
        send(6, Event(kind: .move, deltaX: -5))
        send(7, Event(kind: .move, deltaX: 50))
        XCTAssertEqual(injected.withLock { $0.map(\.0) }, [CGPoint(x: 30, y: 100), CGPoint(x: 30, y: 100), CGPoint(x: 0.5, y: 100), CGPoint(x: 0.5, y: 100), CGPoint(x: 1, y: 100)],
                       "交还之前先走到边上")
        XCTAssertEqual(injected.withLock { $0.compactMap(\.1) }, [3])
        XCTAssertEqual(exits.withLock { $0 }, [CGPoint(x: 995.5, y: 100)], "推过去几点，就从源端屏幕右边往里几点回去（至少 4 点）")
    }

    /// 2026-12-22 真机：快速推回去时一步二三十点，指针停在离边那么远的地方，像撞了墙。
    func test_a_fast_push_back_walks_to_the_edge_before_handing_back() {
        let injected = OSAllocatedUnfairLock<[CGPoint]>(initialState: [])
        let screen = CGRect(x: 0, y: 0, width: 2304, height: 1296)
        let receiver = RemoteScreenBridgePointerReceiver(
            session: 1, geometry: .init(seamEdge: .left, seamFrame: screen, peerSize: screen.size, alignmentOffset: 0, screens: [screen]),
            cursor: CGPoint(x: 28, y: 600), inject: { payload, _ in injected.withLock { $0.append(Wire.decodeInjection(payload)!.point) } },
            onExit: { _ in })
        receiver.receive(Wire.encode(.init(session: 1, sequence: 1, event: Event(kind: .move, deltaX: -40, deltaY: 6))))
        XCTAssertEqual(injected.withLock { $0 }, [CGPoint(x: 1, y: 606)])
    }

    func test_injector_only_works_during_a_takeover_and_releases_what_was_held() {
        let log = InjectionLog()
        let injector = log.makeInjector()
        let shift = Event(kind: .flags, modifiersRaw: CGEventFlags.maskShift.rawValue, keyCode: 56)
        injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .button, down: true)))
        XCTAssertTrue(log.types.isEmpty, "没有接管时送来的一律不理")
        XCTAssertTrue(injector.begin(at: CGPoint(x: 5, y: 6)))
        XCTAssertEqual(log.warps, [CGPoint(x: 5, y: 6)])
        injector.deliver(Wire.encodeInjection(point: CGPoint(x: 6, y: 7), event: Event(kind: .move, deltaX: 1, deltaY: 1)))
        injector.deliver(Wire.encodeInjection(point: CGPoint(x: 7, y: 8), event: Event(kind: .button, down: true)))
        XCTAssertEqual(log.events.map(\.location), [CGPoint(x: 6, y: 7), CGPoint(x: 7, y: 8)])
        XCTAssertEqual(log.warps.count, 1, "只在接管那一下挪指针，逐事件挪会卡住 WindowServer")
        injector.deliver(Wire.encodeInjection(point: CGPoint(x: 7, y: 8), event: Event(kind: .key, down: true, keyCode: 4)))
        injector.deliver(Wire.encodeInjection(point: CGPoint(x: 7, y: 8), event: shift))
        injector.end()
        XCTAssertEqual(Set(log.types.suffix(3)), [.leftMouseUp, .keyUp, .flagsChanged])
        let count = log.types.count
        injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .key, down: true, keyCode: 4)))
        XCTAssertEqual(log.types.count, count)
        log.allowed = false
        XCTAssertFalse(injector.begin(at: .zero), "没有辅助功能授权就不接")
    }

    /// 窗口过去之后只截拖动：松手、按键、滚轮都还是本机的。
    func test_holding_a_drag_takes_only_the_drag() throws {
        let deltas = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let tap = RemoteScreenBridgeEventTap(scope: .leftDrag, onEvent: { event in deltas.withLock { $0.append(event.deltaX) } }, onEscape: {})
        func mouse(_ type: CGEventType, dx: Double = 0) throws -> Bool {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left))
            event.setDoubleValueField(.mouseEventDeltaX, value: dx)
            return tap.captures(type, event)
        }
        XCTAssertTrue(try mouse(.leftMouseDragged, dx: 7))
        XCTAssertFalse(try mouse(.leftMouseUp))
        XCTAssertFalse(try mouse(.leftMouseDown))
        XCTAssertFalse(try mouse(.mouseMoved, dx: 3))
        XCTAssertFalse(tap.captures(.keyDown, try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 4, keyDown: true))))
        XCTAssertEqual(deltas.withLock { $0 }, [7])
        tap.letGo()
        XCTAssertFalse(try mouse(.leftMouseDragged, dx: 7))
    }

    /// 对端的鼠标拖着窗口顶在边上：注入的事件自己带着位置，光挪指针没用。
    func test_injected_positions_stay_inside_the_confined_area_until_it_is_lifted() {
        let log = InjectionLog()
        let injector = log.makeInjector()
        func move(_ x: CGFloat) { injector.deliver(Wire.encodeInjection(point: CGPoint(x: x, y: 50), event: Event(kind: .move, deltaX: 1))) }
        XCTAssertTrue(injector.begin(at: .zero))
        injector.confine(to: CGRect(x: 0, y: 0, width: 1488, height: 982))
        move(1511.5)
        injector.confine(to: nil)
        move(1511.5)
        injector.confine(to: CGRect(x: 0, y: 0, width: 100, height: 100))
        injector.end()
        XCTAssertTrue(injector.begin(at: .zero))
        move(1511.5)
        XCTAssertEqual(log.events.map(\.location.x), [1488, 1511.5, 1511.5], "这次接管的限制不能带到下一次")
    }

    // MARK: - 配置

    /// 两台都没摆过、几乎同时互发第一次同步：以前两边都变成「对方在左边」。
    func test_two_untouched_macs_syncing_at_once_agree_on_opposite_sides() {
        let a = UUID(), b = UUID()
        let storeA = makeStore(localID: a), storeB = makeStore(localID: b)
        let fromA = sync(from: storeA, to: b), fromB = sync(from: storeB, to: a)
        storeA.applyIncomingSync(fromB, from: b.uuidString)
        storeB.applyIncomingSync(fromA, from: a.uuidString)
        for _ in 0..<2 {
            let replyA = sync(from: storeA, to: b, reply: true), replyB = sync(from: storeB, to: a, reply: true)
            storeA.applyIncomingSync(replyB, from: b.uuidString)
            storeB.applyIncomingSync(replyA, from: a.uuidString)
        }
        XCTAssertEqual(storeA.config(for: b.uuidString).peerEdge, storeB.config(for: a.uuidString).peerEdge.opposite)
    }

    func test_pointer_control_is_on_by_default_and_nothing_from_outside_changes_it() {
        let peer = UUID()
        let store = makeStore(localID: UUID())
        XCTAssertTrue(store.isPointerControlAllowed(peer.uuidString))
        store.setPointerControlAllowed(false, for: peer.uuidString)
        XCTAssertEqual(store.pointerBlockedIDs, [peer])
        let incoming = RemoteScreenBridgeSync(
            enabled: true, peerEdge: .left, alignmentOffset: 0, seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: .zero, updatedAtMillis: 5000, acceptsPointer: true)
        store.applyIncomingSync(incoming, from: peer.uuidString)
        store.mergeSnapshot(from: Data("""
        {"\(peer.uuidString)":{"isOn":true,"peerEdge":"top","updatedAtMillis":9000,"acceptsPointer":true,"pointerControl":true}}
        """.utf8))
        XCTAssertEqual(store.config(for: peer.uuidString).peerEdge, .top)
        XCTAssertFalse(store.isPointerControlAllowed(peer.uuidString), "用户关掉的，对端开不了")
        store.remove(for: peer.uuidString)
        XCTAssertTrue(store.isPointerControlAllowed(peer.uuidString), "忘记之后重新配对回到默认")
    }

    func test_the_switch_really_switches_off_and_only_this_mac_can_turn_it_back_on() {
        let peer = UUID()
        let store = makeStore(localID: UUID())
        var config = store.config(for: peer.uuidString)
        config.enabled = false
        store.setConfig(config, for: peer.uuidString)
        XCTAssertFalse(store.config(for: peer.uuidString).isActive)
        store.applyIncomingSync(RemoteScreenBridgeSync(
            enabled: true, peerEdge: .left, alignmentOffset: 0, seamScreenWidth: 1512, seamScreenHeight: 982,
            seamVisibleRect: .zero, updatedAtMillis: 9000), from: peer.uuidString)
        XCTAssertFalse(store.config(for: peer.uuidString).enabled)
        store.mergeSnapshot(from: Data(#"{"\#(peer.uuidString)":{"isOn":true,"updatedAtMillis":99000}}"#.utf8))
        XCTAssertFalse(store.config(for: peer.uuidString).enabled)
    }

    // MARK: - 停泊

    func test_parking_clears_every_screen_and_a_resize_uses_the_same_rule() throws {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: -200, width: 2560, height: 1440),
                       CGRect(x: -1920, y: 100, width: 1920, height: 1080)]
        for edge in RemoteScreenEdge.allCases {
            for size in [CGSize(width: 800, height: 600), CGSize(width: 1400, height: 900)] {
                let parked = try XCTUnwrap(RemoteScreenBridgeGeometry.parkedFrame(windowSize: size, screens: screens, avoiding: edge))
                let shown = screens.reduce(0) { $0 + max(0, $1.intersection(parked).isNull ? 0 : $1.intersection(parked).width) }
                XCTAssertLessThanOrEqual(shown, 1, "\(edge) \(size)")
                XCTAssertFalse(RemoteScreenBridgeGeometry.isReachable(parked, on: screens))
            }
        }
    }

    // MARK: - 性能

    /// 每个移动事件从编码到交给注入器的开销（线程 CPU 时间）与字节数。
    /// 旧路径（JSON 套 JSON，同一台机器同一写法量的）：线上 319 字节、XPC 386 字节、37.5 µs。
    func test_probe_cost_of_one_relayed_move() {
        let event = Event(kind: .move, deltaX: 3.25, deltaY: -1.5, modifiersRaw: 0x100)
        let wire = Wire.encode(.init(session: 1, sequence: 1, event: event))
        let injection = Wire.encodeInjection(point: CGPoint(x: 700, y: 400), event: event)
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let receiver = RemoteScreenBridgePointerReceiver(
            session: 1, geometry: .init(seamEdge: .left, seamFrame: screen, peerSize: screen.size, alignmentOffset: 0, screens: [screen]),
            cursor: CGPoint(x: 700, y: 400), inject: { payload, _ in _ = Wire.decodeInjection(payload) }, onExit: { _ in })
        let rounds = 20_000
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for index in 1...rounds {
            var move = event
            if index % 2 == 0 { move.deltaX = -move.deltaX; move.deltaY = -move.deltaY }
            receiver.receive(Wire.encode(.init(session: 1, sequence: UInt32(index), event: move)))
        }
        let micros = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / Double(rounds) / 1000
        print("PROBE 跨屏键鼠：线上 \(wire.count) 字节，XPC \(injection.count) 字节，编解码 \(String(format: "%.2f", micros)) µs/事件")
        XCTAssertLessThan(micros, 37.5 / 2)
    }

    /// 窗口拖进来时主线程正忙着开窗：指针照样逐帧往前走，主线程后来轮到的旧位置不再把它拽回去。
    func test_a_dragged_in_pointer_keeps_moving_while_the_main_thread_is_busy() throws {
        let moved = OSAllocatedUnfairLock<[RemoteScreenBridgeCursorStateUpdate]>(initialState: [])
        let route = RemoteScreenBridgePeekRoute(macID: "a", windowID: 7, peerID: UUID(), origin: CGPoint(x: 100, y: 10)) { update in
            moved.withLock { $0.append(update) }
        }
        func peek(_ sequence: UInt64, _ x: CGFloat?, window: UInt32 = 7) -> Data {
            RemoteJSON.encode(RemoteScreenBridgeDragEvent(
                windowID: window, phase: .peek, projectedFrame: .zero, sequence: sequence, cursorOnPeer: x.map { CGPoint(x: $0, y: 5) }))
        }
        let frames = [peek(2, nil), peek(3, 1), peek(4, 2), peek(4, 9), peek(3, 8), peek(5, 7, window: 8), peek(6, nil), peek(7, nil)]
        // 主线程就堵在这里等，另一条线程上收。
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { for frame in frames { route.receive(frame) }; done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(moved.withLock { $0.map(\.point) }, [CGPoint(x: 101, y: 15), CGPoint(x: 102, y: 15), nil])
        XCTAssertTrue(route.covers(7, windowID: 7))
        XCTAssertFalse(route.covers(8, windowID: 7))
        XCTAssertFalse(route.covers(7, windowID: 8))
    }

    func test_injector_tags_screen_bridge_events_and_triggers_curtain_unlock_without_leaking() {
        let log = InjectionLog()
        let injector = log.makeInjector()

        // 正常未开幕帘时：注入的事件带跨屏独立标记（非远控穿透标记）。
        XCTAssertTrue(injector.begin(at: CGPoint(x: 10, y: 20)))
        injector.deliver(Wire.encodeInjection(point: CGPoint(x: 12, y: 20), event: Event(kind: .key, down: true, keyCode: 0x35)))
        XCTAssertEqual(log.events.first?.getIntegerValueField(.eventSourceUserData), RemoteInjectedEvent.screenBridgeUserDataTag)
        XCTAssertNotEqual(log.events.first?.getIntegerValueField(.eventSourceUserData), RemoteInjectedEvent.userDataTag)
        injector.end()

        // 幕帘开启时：不挪真实光标、不向底层 App 投递任何事件，点击或按键（含 Esc）直接触发本机解锁解除幕帘。
        let curtainedLog = InjectionLog()
        curtainedLog.isCurtained = true
        let curtainedInjector = curtainedLog.makeInjector()
        XCTAssertTrue(curtainedInjector.begin(at: CGPoint(x: 100, y: 120)))
        XCTAssertTrue(curtainedLog.warps.isEmpty, "幕帘开启时不挪底层光标")

        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .move, deltaX: 20)))
        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .scroll, scrollDY: -8)))
        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .flags, modifiersRaw: CGEventFlags.maskCommand.rawValue, keyCode: 0x37)))
        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .button, button: 0, down: false)))
        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .key, down: false, keyCode: 0x35)))
        XCTAssertTrue(curtainedLog.events.isEmpty)
        XCTAssertEqual(curtainedLog.curtainUnlocks, 0)

        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .button, button: 0, down: true)))
        XCTAssertTrue(curtainedLog.events.isEmpty, "点击不能穿透幕帘落进底层 App")
        XCTAssertEqual(curtainedLog.curtainUnlocks, 1)

        curtainedInjector.deliver(Wire.encodeInjection(point: CGPoint(x: 120, y: 120), event: Event(kind: .key, down: true, keyCode: 0x35)))
        XCTAssertTrue(curtainedLog.events.isEmpty, "按键不能穿透幕帘落进底层 App")
        XCTAssertEqual(curtainedLog.curtainUnlocks, 2)

        curtainedInjector.end()
        XCTAssertTrue(curtainedLog.events.isEmpty, "幕帘拦截掉的按下未入栈，收尾时不补发孤立抬起")
    }
}
