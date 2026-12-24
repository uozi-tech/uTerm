import AppKit
import CoreGraphics
import Foundation
import os
import XCTest
@testable import uTerm

/// 跨屏时的手势：Magic Mouse 双指轻点两下、双指左右扫，要在指针所在的那台 Mac 上生效，本机不动。
@MainActor
final class RemoteScreenBridgeGestureTests: XCTestCase {
    private typealias Wire = RemoteScreenBridgeRelayWire
    private typealias Event = RemoteScreenBridgePointerEvent
    private typealias Gesture = RemoteScreenBridgeGesture

    /// 2026-12-23 在 macOS 27.3 上录的真事件：Magic Mouse 双指轻点两下（打开调度中心）。
    private static let missionControl = Data(base64Encoded: """
    AAAAAgABQDUAAAAAAAFANgAAAAAAAUA3AAAAHgACwDhEs8wARG4VQAACwDkAAAAAAAAAAAABADoAAae1T+j+wgABQDsAAAAAAAFAMwAAAAAAAUA0AAAAAAABAKkAAAorQ3QfFgABQGoAAAAAAAFAawAAAAAARBBtFh90QysKAABu7RAAAQAAAAAAAAAAAAAAAQAAACgAAAAXAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABgADAAAAAAAAAUBuAAAAFwABQG8AAAAAAAFAcAAAAAAAAUCEAAAAAAABQIUAAAAAAAFAcwAAAAAAAUB7AAAABgABQIYAAAAAAAHAfIAAAAAAAcB9gAAAAAABwH6AAAAAAAHAgYAAAAAAAcCCgAAAAAABwIMAAAAAAAFAiAAAAAEAAUCKAAAAAw==
    """, options: .ignoreUnknownCharacters)!
    /// 同一天录的：滚动时伴随的手势，正做到一半。
    private static let scrolling = Data(base64Encoded: """
    AAAAAgABQDUAAAAAAAFANgAAAAAAAUA3AAAAHQACwDhEzl0ARCRmAAACwDkAAAAAAAAAAAABADoAAaeH1O94XAABQDsAAAAAAAFAMwAAAAAAAUA0AAAAAAABAKkAAAoqLALLpgABQGoAAAAAAAFAawAAAAAAVBBtpssCLCoKAABu7RAAAQAAAAAAAAAAAAAAAgAAABwAAAAGAAAAAAAAAgAAAAAAAAAAAAAGAAAAAAAcAAAABgAAAAAAAQIBAAAAAAAAALA2AAAAAAAAAAFAbgAAAAYAAUBvAAAAAAABQHAAAAAAAAFAhAAAAAIAAUCFAAAAAAABwHaAAAAAAAHAd8DAAAAAAcB4AAAAAAABQIcAAAAB
    """, options: .ignoreUnknownCharacters)!

    private func event(_ data: Data = missionControl, phase: Int64? = nil) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(withDataAllocator: nil, data: data as CFData))
        if let phase { event.setIntegerValueField(try XCTUnwrap(CGEventField(rawValue: 132)), value: phase) }
        return event
    }

    private func data(phase: Int64) throws -> Data { try XCTUnwrap(event(phase: phase).data as Data?) }

    // MARK: - 源端

    func test_gestures_during_a_takeover_go_to_the_other_mac_and_never_reach_this_one() throws {
        let forwarded = OSAllocatedUnfairLock<[Event]>(initialState: [])
        let tap = RemoteScreenBridgeEventTap(onEvent: { event in forwarded.withLock { $0.append(event) } }, onEscape: {})
        let doubleTap = try event()
        XCTAssertEqual(doubleTap.type.rawValue, 30)
        XCTAssertTrue(tap.captures(doubleTap.type, doubleTap), "漏给本机的话，动的是这台 Mac 的调度中心")
        XCTAssertEqual(forwarded.withLock { $0.map(\.kind) }, [.gesture])
        XCTAssertEqual(forwarded.withLock { $0.first?.gesture }, Self.missionControl)

        for phase: Int64 in [1, 2, 2, 4] {
            let swipe = try event(phase: phase)
            XCTAssertTrue(tap.captures(swipe.type, swipe))
        }
        XCTAssertEqual(forwarded.withLock { $0.count }, 5)
        tap.letGo()
        XCTAssertFalse(tap.captures(doubleTap.type, doubleTap), "回到本机之后手势照旧归本机")
    }

    func test_a_gesture_already_underway_when_the_pointer_crosses_finishes_on_this_mac() throws {
        let forwarded = OSAllocatedUnfairLock<[Event]>(initialState: [])
        let tap = RemoteScreenBridgeEventTap(onEvent: { event in forwarded.withLock { $0.append(event) } }, onEscape: {})
        for phase: Int64 in [2, 2, 4] {
            let swipe = try event(phase: phase)
            XCTAssertFalse(tap.captures(swipe.type, swipe), "收走后半截，本机会停在两个桌面之间")
        }
        XCTAssertTrue(forwarded.withLock { $0.isEmpty })
        let next = try event(phase: 1)
        XCTAssertTrue(tap.captures(next.type, next), "下一次就归对端了")
    }

    // MARK: - 线格式与坏数据

    func test_gestures_survive_the_wire() throws {
        let gesture = Event(kind: .gesture, modifiersRaw: CGEventFlags.maskShift.rawValue, gesture: Self.scrolling)
        let packet = Wire.Packet(session: 7, sequence: 3, wantsAck: true, event: gesture)
        let encoded = Wire.encode(packet)
        XCTAssertEqual(Wire.decode(encoded), packet)
        XCTAssertNil(Wire.decode(encoded.dropLast()))
        XCTAssertEqual(Wire.decodeInjection(Wire.encodeInjection(point: CGPoint(x: 1, y: 2), event: gesture))?.event, gesture)
    }

    /// 系统还原事件时不检查长度，坏数据当场崩，远控进程一崩那台 Mac 上的远程会话全断。
    func test_damaged_gestures_are_refused_before_the_system_sees_them() throws {
        for sample in [Self.missionControl, Self.scrolling] {
            XCTAssertTrue(Gesture.isWellFormed(sample))
            for length in 0..<sample.count {
                // 正好断在两段之间的，格式仍然是完整的，系统也接得住。
                if Gesture.isWellFormed(sample.prefix(length)) { _ = Gesture.event(from: sample.prefix(length), at: .zero, flags: []) }
            }
        }
        XCTAssertFalse(Gesture.isWellFormed(Self.missionControl.prefix(150)))
        XCTAssertFalse(Gesture.isWellFormed(Data(count: 300)))
        XCTAssertFalse(Gesture.isWellFormed(Self.missionControl + Data(count: Gesture.maxBytes)))

        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var bytes = [UInt8](Bool.random() ? Self.missionControl : Self.scrolling)
            for _ in 0..<Int.random(in: 1...6) { bytes[Int.random(in: 0..<bytes.count)] = UInt8.random(in: 0...255, using: &generator) }
            _ = Gesture.event(from: Data(bytes), at: .zero, flags: [])
            _ = Gesture.cancellation(of: Data(bytes))
        }
    }

    // MARK: - 目标端

    func test_the_injector_replays_a_gesture_as_happening_here_and_now() throws {
        let log = InjectionLog()
        let injector = log.makeInjector()
        let injection = Wire.encodeInjection(point: CGPoint(x: 300, y: 200), event: Event(kind: .gesture, gesture: Self.missionControl))
        injector.deliver(injection)
        XCTAssertTrue(log.events.isEmpty, "没有接管时一律不理")
        XCTAssertTrue(injector.begin(at: .zero))
        injector.deliver(injection)
        let posted = try XCTUnwrap(log.events.first)
        XCTAssertEqual(posted.type.rawValue, 30)
        XCTAssertEqual(posted.location, CGPoint(x: 300, y: 200))
        XCTAssertEqual(posted.getIntegerValueField(.eventSourceUserData), RemoteInjectedEvent.screenBridgeUserDataTag)
        XCTAssertEqual(Double(posted.timestamp), Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)), accuracy: 5e9)
        injector.end()
        XCTAssertEqual(log.events.count, 1, "轻点两下没有「做到一半」，收场时不用补")
    }

    /// 手势通道只能发手势：不能借它绕开键码检查。
    func test_only_gestures_get_through_the_gesture_channel() throws {
        let log = InjectionLog()
        let injector = log.makeInjector()
        XCTAssertTrue(injector.begin(at: .zero))
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 4, keyDown: true)?.data as Data?)
        injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .gesture, gesture: key)))
        XCTAssertTrue(log.events.isEmpty)
    }

    func test_a_gesture_cut_off_by_the_end_of_a_takeover_is_cancelled() throws {
        let log = InjectionLog()
        let injector = log.makeInjector()
        func deliver(_ data: Data) { injector.deliver(Wire.encodeInjection(point: .zero, event: Event(kind: .gesture, gesture: data))) }
        XCTAssertTrue(injector.begin(at: .zero))
        deliver(try data(phase: 1))
        deliver(try data(phase: 2))
        injector.end()
        XCTAssertEqual(log.events.map { Gesture.phase(of: $0) }, [1, 2, 8])

        XCTAssertTrue(injector.begin(at: .zero))
        deliver(try data(phase: 1))
        deliver(try data(phase: 4))
        injector.end()
        XCTAssertEqual(log.events.map { Gesture.phase(of: $0) }, [1, 2, 8, 1, 4], "做完了的不补")

        // 底层那段里的阶段也要一起改，程序坞看的是它。
        let cancelled = try XCTUnwrap(Gesture.cancellation(of: Self.scrolling))
        XCTAssertEqual(cancelled.count, Self.scrolling.count)
        XCTAssertGreaterThanOrEqual(zip(cancelled, Self.scrolling).filter { $0 != $1 }.count, 3)
        XCTAssertEqual(Gesture.phase(of: try event(cancelled)), 8)
    }

    // MARK: - 连着的两台

    private func relayedKinds(peerKnowsGestures: Bool) async throws -> [Event.Kind] {
        let rig = try await BridgeHostRig(peerLacks: peerKnowsGestures ? [] : [RemoteFeature.screenBridgeGestures])
        defer { rig.tearDown() }
        await rig.sync(acceptsPointer: true)
        _ = await rig.until { rig.server.connections.values.contains { $0.screenBridgeAcceptsPointer } }
        rig.system.pointer = CGPoint(x: 1511.5, y: 400)
        rig.controller.pointerMoved(to: rig.system.pointer, delta: CGPoint(x: 6, y: 0))
        _ = await rig.until { !rig.events(.pointerRelayStart).isEmpty }
        let session = try XCTUnwrap(rig.events(.pointerRelayStart).last?.relaySession)
        let kinds = OSAllocatedUnfairLock<[Event.Kind]>(initialState: [])
        rig.client.screenBridgeRelay.withLock {
            $0 = .init { payload in if let event = Wire.decode(payload)?.event { kinds.withLock { $0.append(event.kind) } } }
        }
        rig.send(.pointerRelayAccept, session: session)
        let captured = await rig.until { rig.system.tap?.isCapturing == true }
        XCTAssertTrue(captured)
        rig.system.tap?.emit(Event(kind: .gesture, gesture: Self.missionControl))
        rig.system.tap?.emit(Event(kind: .button, down: true))
        let arrived = await rig.until { kinds.withLock { $0.contains(.button) } }
        XCTAssertTrue(arrived)
        return kinds.withLock { $0 }
    }

    func test_gestures_cross_the_link_but_an_older_version_is_spared_them() async throws {
        let current = try await relayedKinds(peerKnowsGestures: true)
        XCTAssertEqual(current, [.gesture, .button])
        let older = try await relayedKinds(peerKnowsGestures: false)
        XCTAssertEqual(older, [.button], "旧版本不认得手势，发过去它也不回话，键鼠会被当成断了收回来")
    }
}
