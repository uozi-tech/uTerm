#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import os

// 跨屏键鼠中继和系统打交道的两头：源端吞掉本机键鼠的事件 tap、目标端的注入器。中间的编码、合并、坐标累加见
// `RemoteScreenBridgeRelay.swift`。

/// 源端接管本机键鼠的开关（测试里换成假的，不真的吞输入）。
nonisolated protocol RemoteScreenBridgeRelayTapping: AnyObject, Sendable {
    /// 开始吞本机键鼠。失败（没有辅助功能授权）返回 false。
    func start() -> Bool
    func stop()
    /// 左键在接管之前就按着、要带去对端（拖着文件过去）：它松开时也归对端。`start` 之前调。
    func holdLeftButton()
    /// 立刻不再吞键鼠，不等线程收尾。任何线程可调；之后照常 `stop`。
    func letGo()
}

/// 全时跨屏 KVM 源端低延迟指针 / 键鼠中继（零通用控制依赖，含修饰键跟踪与 ⌃⌥⌘Esc / Delete 紧急召回）。
nonisolated final class RemoteScreenBridgeEventTap: RemoteScreenBridgeRelayTapping, @unchecked Sendable {
    static let emergencyInterruptKeyCodes: Set<UInt16> = [0x35, 0x33, 0x75]
    /// 跨屏拖窗期间，隐藏硬件光标相对停泊点漂移达到此距离（点）时重新钉回停泊点，防止重新踩入 Dock 1 pt 热边。
    static let dragHoldRepinDrift: CGFloat = 12

    private nonisolated(unsafe) static let dragRetreatSource: CGEventSource? = {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = RemoteInjectedEvent.screenBridgeDragRetreatTag
        source?.localEventsSuppressionInterval = 0
        return source
    }()

    /// 向本机 WindowServer / WindowManager 补发两步带同组 `mouseEventNumber` 的内缩 `leftMouseDragged` 帧，
    /// 立即退出边缘 20 pt / 60 pt 分屏热区与 0.75 s 换桌面驻留计时器，并把速度窗口重置为向内。
    static func postDragRetreat(
        from start: CGPoint,
        to target: CGPoint,
        mouseEventNumber: Int64?,
        post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    ) {
        let dxTotal = target.x - start.x
        let dyTotal = target.y - start.y
        guard hypot(dxTotal, dyTotal) >= 0.5 else { return }
        let mid = CGPoint(x: start.x + dxTotal * 0.5, y: start.y + dyTotal * 0.5)
        var previous = start
        for point in [mid, target] {
            guard let drag = CGEvent(
                mouseEventSource: dragRetreatSource,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: point,
                mouseButton: .left
            ) else { continue }
            let dx = Double(point.x - previous.x)
            let dy = Double(point.y - previous.y)
            previous = point
            drag.flags = []
            drag.setIntegerValueField(.eventSourceUserData, value: RemoteInjectedEvent.screenBridgeDragRetreatTag)
            drag.setIntegerValueField(.mouseEventClickState, value: 1)
            drag.setDoubleValueField(.mouseEventDeltaX, value: dx)
            drag.setDoubleValueField(.mouseEventDeltaY, value: dy)
            drag.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            drag.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            if let mouseEventNumber {
                drag.setIntegerValueField(.mouseEventNumber, value: mouseEventNumber)
            }
            post(drag)
        }
    }

    static func isEmergencyInterrupt(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        emergencyInterruptKeyCodes.contains(keyCode)
            && flags.isSuperset(of: [.maskControl, .maskAlternate, .maskCommand])
            && !flags.contains(.maskShift)
    }
    /// 跟踪在 `.cghidEventTap`（`.headInsertEventTap`）被吞掉的修饰键，确保 `⌘C`/`⌘V`/`⌃Space` 等组合键完整保留修饰位。
    fileprivate nonisolated struct RelayModifierTracker: Sendable {
        static let allModifierKeyCodes: [UInt16] = [
            0x37, 0x36, // Command
            0x38, 0x3C, // Shift
            0x3A, 0x3D, // Option
            0x3B, 0x3E, // Control
            0x3F,       // Function / Globe
        ]

        private(set) var heldKeyCodes: Set<UInt16> = []

        static func flag(forKeyCode code: UInt16) -> CGEventFlags? {
            switch code {
            case 0x37, 0x36: return .maskCommand
            case 0x38, 0x3C: return .maskShift
            case 0x3A, 0x3D: return .maskAlternate
            case 0x3B, 0x3E: return .maskControl
            case 0x3F: return .maskSecondaryFn
            default: return nil
            }
        }

        var activeFlags: CGEventFlags {
            var result: CGEventFlags = []
            for code in heldKeyCodes {
                if let flag = Self.flag(forKeyCode: code) { result.insert(flag) }
            }
            return result
        }

        mutating func seed() {
            heldKeyCodes.removeAll()
            for code in Self.allModifierKeyCodes where CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code)) {
                heldKeyCodes.insert(code)
            }
        }

        mutating func handleFlagsChanged(keyCode: UInt16, rawFlags: CGEventFlags) -> CGEventFlags {
            if let flag = Self.flag(forKeyCode: keyCode) {
                if !rawFlags.contains(flag) {
                    heldKeyCodes.remove(keyCode)
                    for code in Self.allModifierKeyCodes where Self.flag(forKeyCode: code) == flag {
                        heldKeyCodes.remove(code)
                    }
                } else if !heldKeyCodes.contains(keyCode) {
                    heldKeyCodes.insert(keyCode)
                } else {
                    heldKeyCodes.remove(keyCode)
                }
            }
            return rawFlags.union(activeFlags)
        }

        func effectiveFlags(rawFlags: CGEventFlags) -> CGEventFlags {
            rawFlags.union(activeFlags)
        }
    }

    fileprivate nonisolated final class TapContext: @unchecked Sendable {
        nonisolated struct State: @unchecked Sendable {
            var tap: CFMachPort?
            var runLoop: CFRunLoop?
            var stopped = false
            var modifierTracker = RelayModifierTracker()
            /// 接管之后才按下的。松开时不在里面的，按下那一下是本机收走的，松开也得给本机，不然它一直当还按着。
            var capturedButtons: Set<UInt8> = []
            var capturedKeys: Set<UInt16> = []
            var capturedModifiers: Set<UInt16> = []
            /// 接管之后才开始的手势。接管前做到一半的那次留给本机做完，不然程序坞停在两个桌面之间。
            var capturedGestures: Set<RemoteScreenBridgeGesture.Track> = []

            /// 按下就记住并归对端；松开时看按下归谁。
            static func claims<Code: Hashable>(_ code: Code, down: Bool, in captured: inout Set<Code>) -> Bool {
                guard down else { return captured.remove(code) != nil }
                captured.insert(code)
                return true
            }
        }

        let scope: RemoteScreenBridgeEventTap.Scope
        let onEvent: @Sendable (RemoteScreenBridgePointerEvent) -> Void
        let onEscape: @Sendable () -> Void
        let repinCursor: @Sendable (CGPoint) -> Void
        let lock = OSAllocatedUnfairLock(initialState: State())
        let createdFlag = OSAllocatedUnfairLock(initialState: false)
        let readySemaphore = DispatchSemaphore(value: 0)
        let exitSemaphore = DispatchSemaphore(value: 0)

        init(scope: RemoteScreenBridgeEventTap.Scope, onEvent: @escaping @Sendable (RemoteScreenBridgePointerEvent) -> Void,
             onEscape: @escaping @Sendable () -> Void, repinCursor: @escaping @Sendable (CGPoint) -> Void) {
            self.scope = scope
            self.onEvent = onEvent
            self.onEscape = onEscape
            self.repinCursor = repinCursor
        }
    }

    private let context: TapContext
    private var started = false

    enum Scope: Sendable {
        /// 全部键鼠都归对端。
        case everything
        /// 只截按住左键的移动：窗口已经过去了，真指针要停在本机 `heldAt`；`heldAt` 非空时顺带把松手位置钉在 `heldAt`。
        case leftDrag(heldAt: CGPoint? = nil)

        var mask: CGEventMask {
            let types: [UInt32] = switch self {
            case .leftDrag(let heldAt):
                heldAt == nil
                    ? [CGEventType.leftMouseDragged.rawValue]
                    : [CGEventType.leftMouseDragged.rawValue, CGEventType.leftMouseUp.rawValue]
            case .everything:
                [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                 .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel, .keyDown, .keyUp,
                 .flagsChanged].map(\.rawValue) + RemoteScreenBridgeGesture.types
            }
            return types.reduce(0) { $0 | (1 << CGEventMask($1)) }
        }
    }

    /// 两个回调都在 tap 线程上调。
    init(scope: Scope = .everything, onEvent: @escaping @Sendable (RemoteScreenBridgePointerEvent) -> Void,
         onEscape: @escaping @Sendable () -> Void,
         repinCursor: @escaping @Sendable (CGPoint) -> Void = { RemoteScreenBridgeCursor.warp(toGlobalCG: $0) }) {
        self.context = TapContext(scope: scope, onEvent: onEvent, onEscape: onEscape, repinCursor: repinCursor)
    }

    func start() -> Bool {
        guard !started else { return true }
        let ctx = context
        ctx.lock.withLock { $0.modifierTracker.seed() }
        let thread = Thread {
            defer { ctx.exitSemaphore.signal() }
            let mask = ctx.scope.mask
            let userInfo = Unmanaged.passRetained(ctx).toOpaque()
            let createdTap = CGEvent.tapCreate(
                tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: Self.tapCallback, userInfo: userInfo
            ) ?? CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: Self.tapCallback, userInfo: userInfo
            )
            guard let tap = createdTap else {
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                ctx.createdFlag.withLock { $0 = false }
                ctx.readySemaphore.signal()
                return
            }
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                CFMachPortInvalidate(tap)
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                ctx.createdFlag.withLock { $0 = false }
                ctx.readySemaphore.signal()
                return
            }
            let runLoop = CFRunLoopGetCurrent()
            // tap 与 run loop 不是 Sendable：只在这个线程上用，锁里只是记下来给 `letGo` / `stop`。
            let alreadyStopped = ctx.lock.withLockUnchecked { state -> Bool in
                if state.stopped { return true }
                state.tap = tap
                state.runLoop = runLoop
                return false
            }
            if alreadyStopped {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                ctx.createdFlag.withLock { $0 = false }
                ctx.readySemaphore.signal()
                return
            }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ctx.createdFlag.withLock { $0 = true }
            ctx.readySemaphore.signal()

            while !ctx.lock.withLock({ $0.stopped }) {
                CFRunLoopRunInMode(.defaultMode, 0.25, false)
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFMachPortInvalidate(tap)
            ctx.lock.withLock { state in
                state.tap = nil
                state.runLoop = nil
            }
            Unmanaged<TapContext>.fromOpaque(userInfo).release()
        }
        thread.name = "com.uozi.uTerm.ScreenBridge.pointerRelay"
        thread.qualityOfService = .userInteractive
        thread.start()

        let waited = ctx.readySemaphore.wait(timeout: .now() + .milliseconds(500))
        let ok = waited == .success && ctx.createdFlag.withLock { $0 }
        if !ok {
            stop()
            return false
        }
        started = true
        return true
    }

    func holdLeftButton() { context.lock.withLock { _ = $0.capturedButtons.insert(0) } }

    func letGo() {
        let snapshot = context.lock.withLock { state -> TapContext.State in
            state.stopped = true
            return state
        }
        if let tap = snapshot.tap { CGEvent.tapEnable(tap: tap, enable: false) }
    }

    func stop() {
        let snapshot = context.lock.withLock { state -> TapContext.State in
            state.stopped = true
            return state
        }
        if let tap = snapshot.tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop = snapshot.runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopStop(runLoop)
            CFRunLoopWakeUp(runLoop)
        }
        if started {
            _ = context.exitSemaphore.wait(timeout: .now() + .milliseconds(300))
            started = false
        }
    }

    private nonisolated static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let ctx = Unmanaged<TapContext>.fromOpaque(userInfo).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let snapshot = ctx.lock.withLock { state -> TapContext.State in
                state.modifierTracker.seed()
                return state
            }
            if !snapshot.stopped, let tap = snapshot.tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        if RemoteInjectedEvent.isAnyInjected(event.getIntegerValueField(.eventSourceUserData)) {
            return Unmanaged.passUnretained(event)
        }
        return ctx.captures(type, event) ? nil : Unmanaged.passUnretained(event)
    }

    /// 一个事件归谁：true = 吞掉、已转给对端；false = 照常给本机。测试直接调它，不用真的装 tap。
    func captures(_ type: CGEventType, _ event: CGEvent) -> Bool { context.captures(type, event) }
}

private extension RemoteScreenBridgeEventTap.TapContext {
    nonisolated func captures(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let ctx = self
        if ctx.lock.withLock({ $0.stopped }) { return false }
        guard ctx.scope.mask & (1 << CGEventMask(type.rawValue)) != 0 else { return false }

        let dx = event.getDoubleValueField(.mouseEventDeltaX)
        let dy = event.getDoubleValueField(.mouseEventDeltaY)
        let rawFlags = event.flags

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let mods = ctx.lock.withLock { $0.modifierTracker.effectiveFlags(rawFlags: rawFlags).rawValue }
            if dx != 0 || dy != 0 {
                ctx.onEvent(RemoteScreenBridgePointerEvent(kind: .move, deltaX: dx, deltaY: dy, modifiersRaw: mods))
            }
            if case .leftDrag(let heldAt?) = ctx.scope, type == .leftMouseDragged,
               hypot(event.location.x - heldAt.x, event.location.y - heldAt.y) >= RemoteScreenBridgeEventTap.dragHoldRepinDrift {
                ctx.repinCursor(heldAt)
            }
            return true

        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            if case .leftDrag(let heldAt?) = ctx.scope, type == .leftMouseUp {
                event.location = heldAt
                event.setDoubleValueField(.mouseEventDeltaX, value: 0)
                event.setDoubleValueField(.mouseEventDeltaY, value: 0)
                event.setIntegerValueField(.mouseEventDeltaX, value: 0)
                event.setIntegerValueField(.mouseEventDeltaY, value: 0)
                ctx.repinCursor(heldAt)
                return false
            }
            let mods = ctx.lock.withLock { $0.modifierTracker.effectiveFlags(rawFlags: rawFlags).rawValue }
            let button: UInt8
            let down: Bool
            switch type {
            case .leftMouseDown: button = 0; down = true
            case .leftMouseUp: button = 0; down = false
            case .rightMouseDown: button = 1; down = true
            case .rightMouseUp: button = 1; down = false
            case .otherMouseDown:
                button = UInt8(clamping: max(2, event.getIntegerValueField(.mouseEventButtonNumber)))
                down = true
            default:
                button = UInt8(clamping: max(2, event.getIntegerValueField(.mouseEventButtonNumber)))
                down = false
            }
            guard ctx.lock.withLock({ State.claims(button, down: down, in: &$0.capturedButtons) }) else { return false }
            let clicks = max(1, Int(event.getIntegerValueField(.mouseEventClickState)))
            ctx.onEvent(RemoteScreenBridgePointerEvent(
                kind: .button, deltaX: dx, deltaY: dy, button: button, down: down, clickCount: clicks, modifiersRaw: mods
            ))
            return true

        case .scrollWheel:
            let mods = ctx.lock.withLock { $0.modifierTracker.effectiveFlags(rawFlags: rawFlags).rawValue }
            let precise = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let sdx = precise
                ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
                : Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            let sdy = precise
                ? event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
                : Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            let phaseRaw = UInt32(clamping: event.getIntegerValueField(.scrollWheelEventScrollPhase))
            let momentumRaw = UInt32(clamping: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
            ctx.onEvent(RemoteScreenBridgePointerEvent(
                kind: .scroll, modifiersRaw: mods, scrollDX: sdx, scrollDY: sdy,
                scrollPhaseRaw: phaseRaw, scrollMomentumRaw: momentumRaw, scrollPrecise: precise
            ))
            return true

        case .keyDown, .keyUp:
            let code = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            let flags = ctx.lock.withLock { $0.modifierTracker.effectiveFlags(rawFlags: rawFlags) }
            // 紧急召回热键 `⌃⌥⌘Esc` / `⌃⌥⌘Delete` / `⌃⌥⌘ForwardDelete`：立刻释放跨屏 KVM 回到本机。
            if RemoteScreenBridgeEventTap.isEmergencyInterrupt(keyCode: code, flags: flags) {
                if type == .keyDown {
                    // 这一下起就不再吞：主线程正忙时用户也能马上拿回键鼠，且至多触发一次。
                    let shouldFire = ctx.lock.withLock { state -> Bool in
                        guard !state.stopped else { return false }
                        state.stopped = true
                        return true
                    }
                    if shouldFire { ctx.onEscape() }
                }
                return true
            }
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let isCaptured = ctx.lock.withLock { state in
                // 连发的是接管前就按着的那个键：和它的松开一样归本机。
                isRepeat ? state.capturedKeys.contains(code)
                    : State.claims(code, down: type == .keyDown, in: &state.capturedKeys)
            }
            guard isCaptured else { return false }
            ctx.onEvent(RemoteScreenBridgePointerEvent(
                kind: .key, down: type == .keyDown, modifiersRaw: flags.rawValue, keyCode: code, isRepeat: isRepeat
            ))
            return true

        case .flagsChanged:
            let code = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            let (flags, isCaptured) = ctx.lock.withLock { state in
                let flags = state.modifierTracker.handleFlagsChanged(keyCode: code, rawFlags: rawFlags)
                guard RemoteScreenBridgeEventTap.RelayModifierTracker.flag(forKeyCode: code) != nil else { return (flags, true) }
                return (flags, State.claims(code, down: state.modifierTracker.heldKeyCodes.contains(code),
                                            in: &state.capturedModifiers))
            }
            ctx.onEvent(RemoteScreenBridgePointerEvent(
                kind: .flags, modifiersRaw: flags.rawValue, keyCode: code
            ))
            // 接管前按着的修饰键松开了：对端一直带着它（见 `seed`），本机也要知道。
            return isCaptured

        case _ where RemoteScreenBridgeGesture.types.contains(type.rawValue):
            let track = RemoteScreenBridgeGesture.track(of: event), phase = RemoteScreenBridgeGesture.phase(of: event)
            let isOngoing = phase & RemoteScreenBridgeGesture.Phase.ongoing != 0
            let isMidway = phase & (RemoteScreenBridgeGesture.Phase.ongoing | RemoteScreenBridgeGesture.Phase.over) != 0
                && phase & RemoteScreenBridgeGesture.Phase.began == 0
            let isCaptured = ctx.lock.withLock { state in
                if isMidway, !state.capturedGestures.contains(track) { return false }
                if isOngoing { state.capturedGestures.insert(track) } else if isMidway { state.capturedGestures.remove(track) }
                return true
            }
            guard isCaptured else { return false }
            if let data = event.data as Data?, data.count <= RemoteScreenBridgeGesture.maxBytes {
                let mods = ctx.lock.withLock { $0.modifierTracker.effectiveFlags(rawFlags: rawFlags).rawValue }
                ctx.onEvent(RemoteScreenBridgePointerEvent(kind: .gesture, modifiersRaw: mods, gesture: data))
            }
            return true

        default:
            return false
        }
    }
}

/// 目标端全局事件注入器，运行在拥有辅助功能授权的远控进程里。任何线程可调：平时由 XPC 队列直接调，不经主线程。
/// 只在 `begin` 与 `end` 之间注入：没有接管在进行时送来的事件一律不理。
nonisolated final class RemoteScreenBridgeRelayInjector: RemoteScreenBridgeRelaySink, @unchecked Sendable {
    private let post: @Sendable (CGEvent) -> Void
    private let warp: @Sendable (CGPoint) -> Void
    private let canPost: @Sendable () -> Bool
    private let isCurtained: @Sendable () -> Bool
    private let onCurtainUnlock: @Sendable () -> Void
    private let source: CGEventSource? = RemoteScreenBridgeRelayInjector.makeSource()
    private let lock = NSLock()
    // 以下都在 `lock` 里读写；投递也在锁里，先后才不会乱。
    private var isActive = false
    private var pressedButtons: Set<UInt8> = []
    private var pressedKeys: Set<UInt16> = []
    private var lastFlags: CGEventFlags = []
    private var lastPoint: CGPoint = .zero
    /// 注入的位置不许出这一块。
    private var bounds: CGRect?
    private var pressOrdinal: Int64 = 0
    /// 还没做完的手势，和它最近的那一条。
    private var openGestures: [RemoteScreenBridgeGesture.Track: Data] = [:]

    static func makeSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = RemoteInjectedEvent.screenBridgeUserDataTag
        return source
    }

    /// 手势投到会话这一层：真机验过调度中心在这一层有反应（2026-12-23）。
    static let postToSystem: @Sendable (CGEvent) -> Void = {
        $0.post(tap: RemoteScreenBridgeGesture.types.contains($0.type.rawValue) ? .cgSessionEventTap : .cghidEventTap)
    }

    init(post: @escaping @Sendable (CGEvent) -> Void = postToSystem,
         warp: @escaping @Sendable (CGPoint) -> Void = { RemoteScreenBridgeCursor.warp(toGlobalCG: $0) },
         canPost: @escaping @Sendable () -> Bool = { RemoteDesktopPermissions.canPostEventsNow() },
         isCurtained: @escaping @Sendable () -> Bool = { RemoteCurtain.isBlockingLocalInput },
         onCurtainUnlock: @escaping @Sendable () -> Void = { RemoteCurtain.requestLocalUnlock() }) {
        self.post = post
        self.warp = warp
        self.canPost = canPost
        self.isCurtained = isCurtained
        self.onCurtainUnlock = onCurtainUnlock
    }

    /// 对端的键鼠要接管了：注入得进去就把指针放到落点，返回 true。
    func begin(at point: CGPoint) -> Bool {
        guard canPost() else { return false }
        lock.withLock {
            releaseLocked()
            isActive = true
            lastPoint = point
        }
        if !isCurtained() {
            warp(point)
        }
        return true
    }

    /// 接管结束（正常交还、断线、授权收回）：替对端松开还按着的键。
    /// - Parameter cancelsDrag: 左键正拖着东西：先按 Esc 取消，不然松开就是在指针恰好停着的地方放下了。
    func end(cancelsDrag: Bool = false) {
        lock.withLock {
            if cancelsDrag, isActive, pressedButtons.contains(0) {
                for down in [true, false] {
                    guard let key = CGEvent(keyboardEventSource: source, virtualKey: 0x35, keyDown: down) else { continue }
                    key.flags = []
                    post(key)
                }
            }
            releaseLocked()
            isActive = false
        }
    }

    /// 对端按着的左键先在本机松开（拖着的东西已经接走）。对端随后报来的松开就不再注入一次。
    func releaseLeftButton() {
        lock.withLock {
            guard isActive, pressedButtons.remove(0) != nil else { return }
            postButton(0, down: false, clicks: 1, flags: [])
        }
    }

    /// 之后的位置都夹在 `bounds` 里，nil = 不限。接管结束自动解除。
    func confine(to bounds: CGRect?) { lock.withLock { self.bounds = bounds } }

    func deliver(_ injection: Data) {
        guard let (point, event) = RemoteScreenBridgeRelayWire.decodeInjection(injection) else { return }
        lock.withLock {
            guard isActive else { return }
            injectLocked(event, at: point)
        }
    }

    func deliver(_ injection: Data, reply: @escaping @Sendable (Bool) -> Void) {
        deliver(injection)
        // 授权问系统要走进程间调用，只在对端要回话时（约每秒两次）问，不逐事件问。
        reply(lock.withLock { isActive } && canPost())
    }

    /// 不属于任何一次接管的左键：接住、接着按住本机正拖着的东西时用。
    func postLeftButton(down: Bool, at point: CGPoint) {
        lock.withLock {
            lastPoint = point
            if isCurtained() {
                if down { onCurtainUnlock() }
                return
            }
            if down { pressOrdinal &+= 1 }
            postButton(0, down: down, clicks: 1, flags: [])
        }
    }

    private func releaseLocked() {
        defer { bounds = nil }
        guard isActive else { return }
        for button in pressedButtons { postButton(button, down: false, clicks: 1, flags: []) }
        pressedButtons.removeAll()
        for key in pressedKeys {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { continue }
            event.flags = []
            post(event)
        }
        pressedKeys.removeAll()
        for data in openGestures.values {
            guard let cancelled = RemoteScreenBridgeGesture.cancellation(of: data),
                  let event = RemoteScreenBridgeGesture.event(from: cancelled, at: lastPoint, flags: []) else { continue }
            post(event)
        }
        openGestures.removeAll()
        if !lastFlags.isEmpty {
            lastFlags = []
            postFlags([], keyCode: 0x37)
        }
    }

    private func injectLocked(_ event: RemoteScreenBridgePointerEvent, at point: CGPoint) {
        lastPoint = bounds.map { CGPoint(x: min(max(point.x, $0.minX), $0.maxX), y: min(max(point.y, $0.minY), $0.maxY)) } ?? point
        if isCurtained() {
            if (event.kind == .button && event.down) || (event.kind == .key && event.down) {
                onCurtainUnlock()
            }
            return
        }
        let flags = CGEventFlags(rawValue: event.modifiersRaw)
        switch event.kind {
        // 投递的鼠标事件自己带着位置，指针跟着走。不再逐事件 `CGWarpMouseCursorPosition`：它要等 WindowServer，
        // 2026-12-22 实测偶尔一次 4–11 ms，120 Hz 屏上就是掉帧。
        case .move:
            guard event.deltaX != 0 || event.deltaY != 0 else { return }
            postMove(event, flags: flags)
        case .button:
            if event.down {
                if pressedButtons.isEmpty { pressOrdinal &+= 1 }
                pressedButtons.insert(event.button)
            } else if pressedButtons.remove(event.button) == nil {
                return
            }
            postButton(event.button, down: event.down, clicks: event.clickCount, flags: flags)
        case .scroll:
            postScroll(event, flags: flags)
        case .key:
            if event.down { pressedKeys.insert(event.keyCode) } else { pressedKeys.remove(event.keyCode) }
            guard let key = CGEvent(keyboardEventSource: source, virtualKey: event.keyCode, keyDown: event.down) else { return }
            key.flags = flags
            key.setIntegerValueField(.keyboardEventAutorepeat, value: event.isRepeat ? 1 : 0)
            post(key)
        case .flags:
            lastFlags = flags
            postFlags(flags, keyCode: event.keyCode)
        case .gesture:
            guard let gesture = RemoteScreenBridgeGesture.event(from: event.gesture, at: lastPoint, flags: flags) else { return }
            let phase = RemoteScreenBridgeGesture.phase(of: gesture)
            if phase & RemoteScreenBridgeGesture.Phase.ongoing != 0 {
                openGestures[RemoteScreenBridgeGesture.track(of: gesture)] = event.gesture
            } else if phase & RemoteScreenBridgeGesture.Phase.over != 0 {
                openGestures[RemoteScreenBridgeGesture.track(of: gesture)] = nil
            }
            post(gesture)
        }
    }

    private func postMove(_ event: RemoteScreenBridgePointerEvent, flags: CGEventFlags) {
        let type: CGEventType, button: CGMouseButton
        if pressedButtons.contains(0) {
            (type, button) = (.leftMouseDragged, .left)
        } else if pressedButtons.contains(1) {
            (type, button) = (.rightMouseDragged, .right)
        } else if let other = pressedButtons.first {
            (type, button) = (.otherMouseDragged, CGMouseButton(rawValue: UInt32(other)) ?? .center)
        } else {
            (type, button) = (.mouseMoved, .left)
        }
        guard let move = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: lastPoint, mouseButton: button)
        else { return }
        move.flags = flags
        move.setDoubleValueField(.mouseEventDeltaX, value: event.deltaX)
        move.setDoubleValueField(.mouseEventDeltaY, value: event.deltaY)
        move.setIntegerValueField(.mouseEventDeltaX, value: Int64(event.deltaX.rounded()))
        move.setIntegerValueField(.mouseEventDeltaY, value: Int64(event.deltaY.rounded()))
        if !pressedButtons.isEmpty {
            move.setIntegerValueField(.mouseEventNumber, value: RemoteMouseEventNumber.computerUse.number(pressOrdinal))
        }
        post(move)
    }

    private func postButton(_ raw: UInt8, down: Bool, clicks: Int, flags: CGEventFlags) {
        let type: CGEventType, button: CGMouseButton
        switch raw {
        case 0: (type, button) = (down ? .leftMouseDown : .leftMouseUp, .left)
        case 1: (type, button) = (down ? .rightMouseDown : .rightMouseUp, .right)
        default: (type, button) = (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(raw)) ?? .center)
        }
        guard let press = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: lastPoint, mouseButton: button)
        else { return }
        press.flags = flags
        press.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        press.setIntegerValueField(.mouseEventNumber, value: RemoteMouseEventNumber.computerUse.number(pressOrdinal))
        if raw >= 2 { press.setIntegerValueField(.mouseEventButtonNumber, value: Int64(raw)) }
        post(press)
    }

    private func postScroll(_ event: RemoteScreenBridgePointerEvent, flags: CGEventFlags) {
        guard let scroll = CGEvent(scrollWheelEvent2Source: source, units: event.scrollPrecise ? .pixel : .line, wheelCount: 2,
                                   wheel1: Int32(event.scrollDY.rounded()), wheel2: Int32(event.scrollDX.rounded()), wheel3: 0)
        else { return }
        scroll.flags = flags
        if event.scrollPrecise {
            scroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            scroll.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: event.scrollDY)
            scroll.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: event.scrollDX)
        }
        scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(event.scrollPhaseRaw))
        scroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(event.scrollMomentumRaw))
        post(scroll)
    }

    private func postFlags(_ flags: CGEventFlags, keyCode: UInt16) {
        guard let changed = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        changed.type = .flagsChanged
        changed.flags = flags
        post(changed)
    }
}
#endif
