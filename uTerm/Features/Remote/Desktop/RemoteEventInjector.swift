import AppKit
import CoreGraphics
import Foundation
import os

/// 缓存宿主机锁屏状态，供 120Hz 远端输入热路径零 IPC 读取（不再每帧调 `CGSessionCopyCurrentDictionary()`）。
private nonisolated final class RemoteScreenLockStateCache: @unchecked Sendable {
    static let shared = RemoteScreenLockStateCache()

    private let locked: OSAllocatedUnfairLock<Bool>
    private var observers: [NSObjectProtocol] = []

    private init() {
        locked = OSAllocatedUnfairLock(initialState: RemoteScreenLock.isLocked())
        let center = DistributedNotificationCenter.default()
        let lockedState = locked
        observers.append(center.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { _ in
            lockedState.withLock { $0 = true }
        })
        observers.append(center.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil
        ) { _ in
            lockedState.withLock { $0 = false }
        })
        refresh()
    }

    var isLocked: Bool { locked.withLock { $0 } }

    func refresh() {
        let current = RemoteScreenLock.isLocked()
        locked.withLock { $0 = current }
    }
}

/// 合成鼠标点击用的 `mouseEventNumber` 编号段。
///
/// macOS 27 按这个号把按下和抬起配成一次点击，同时在动的几路注入（人的远程桌面、程序的屏幕会话、过系统验证框、
/// 窗口模式激活后垫的那一下）号要错开，否则系统会把这一路的抬起配给那一路的按下。这个字段实际只存有符号 16 位
/// （2026-12-06 实测：写 `1 << 16` 读回 0、写 `(1 << 29) + 1` 读回 1），所以把 16 位四等分，各占一段、段内到头回绕。
nonisolated enum RemoteMouseEventNumber: Int64, CaseIterable, Sendable {
    /// 人的远程桌面（`RemoteEventInjector` 的默认段）。
    case desktop = 0
    /// 程序的屏幕会话（computer use）。
    case computerUse = 16_384
    /// 窗口模式点进后台窗口之前，在窗口外垫的那一下（`RemoteWindowInputTarget`）。
    case windowPrimer = -32_768
    /// 过系统验证框时点框的标题区（`RemoteAuthPromptTypist`）。
    case authPrompt = -16_384

    static let bandSize: Int64 = 1 << 14

    /// 本段第 `ordinal` 个号（从 1 数起）。落在 `rawValue + 1 … rawValue + bandSize - 1`，不用段首，到头回绕。
    func number(_ ordinal: Int64) -> Int64 {
        rawValue + 1 + (max(ordinal, 1) - 1) % (Self.bandSize - 1)
    }
}

/// 主控端滚动源时间戳 → 被控端单调时间戳映射器。
///
/// macOS 27 `NSScrollingAnimator` 在 `.began → .changed → .ended` 期间按 `(scrollingDelta, event.timestamp)` 计算脱手初速度，
/// 并在 `.ended` 时直接启动内部 `CADisplayLink` 惯性曲线（忽略 `.momentumBegan / .momentum` 的位移，只认 `.momentumEnded` 停表）。
/// 若直接打被控端收包时刻（`now()`），跨进程管道 / `MainActor` / TCP 批处理会把 50ms 拨动压进同一毫秒导致速度失真或整段归零，
/// 网络抖动拖慢 `.ended` 超过 `NSScrollViewScrollVelocityZeroingTimeout` 则会把惯性清零。
/// 这里以每次手势起点对齐被控端时钟，并在同一手势（或 500ms 内的一串离散滚轮刻度）内严格保持主控端相邻事件的真实 `Δt`。
nonisolated struct RemoteScrollClockMapper: Sendable {
    static let discreteBurstResetNanos: UInt64 = 500_000_000
    static let maxGestureStepNanos: UInt64 = 2_000_000_000

    private var lastClientNanos: UInt64?
    private var lastHostNanos: UInt64 = 0

    mutating func map(clientNanos: UInt64?, phase: RemoteScrollPhase, hostNow: UInt64) -> UInt64? {
        guard let clientNanos, clientNanos > 0 else {
            lastClientNanos = nil
            lastHostNanos = max(lastHostNanos, hostNow)
            return nil
        }
        let startsFresh: Bool
        if phase == .began {
            startsFresh = true
        } else if let prevClient = lastClientNanos, clientNanos >= prevClient {
            let delta = clientNanos - prevClient
            startsFresh = (phase == .none && delta > Self.discreteBurstResetNanos)
                || delta > Self.maxGestureStepNanos
        } else {
            startsFresh = true
        }

        let mapped: UInt64
        if startsFresh || lastClientNanos == nil {
            mapped = max(hostNow, lastHostNanos > 0 ? lastHostNanos &+ 1_000 : 0)
        } else {
            let delta = clientNanos - lastClientNanos!
            mapped = lastHostNanos &+ delta
        }
        lastClientNanos = clientNanos
        lastHostNanos = mapped
        return mapped
    }
}

/// 把手机的输入合成成 `CGEvent` 投进系统（调研 §3.6 / §3.7）。
///
/// 需要「辅助功能」授权（PostEvent 沿用 Accessibility 的授权）；没有授权时 `post` 静默无效，
/// 所以开流时先查 `CGPreflightPostEventAccess`，没授权就告诉手机「只能看」，根本不建这个对象。
///
/// 鼠标事件按 macOS 27 的要求成组：一次按下到抬起之间的按下、拖动、抬起带同一个
/// `mouseEventNumber`。不设的话编号由系统逐个分配，macOS 27 不把抬起认作那次按下的结束，
/// 点击变成按住不放、窗口也拖不动（Chromium 远程桌面同样的修复：4e33c976af，2026-10）。
///
/// 两条投递路：
/// - 全局输入通道（`.cghidEventTap`）：看整块显示器时用。等于真的动了鼠标，Mac 上的指针跟着走。
/// - 按进程投递（`windowTarget` 不为 nil，见 `RemoteWindowInputTarget`）：只看一个窗口、主控端要了「独立键鼠」时用。
///   Mac 上的指针不动，手机上的指针画在 `virtualPointer`。
///
/// 只看一个窗口又走全局通道时（主控端关了独立键鼠、或者建不了投递目标），按下之前先看一眼这个点上最上面的窗口是不是
/// 别的 App 的：是就先把要看的窗口提到最前再点，免得点到别人头上（`pressGuard`）。
///
/// 只在连接队列上调用（串行），按键状态（哪个键按着、上次点击位置）因此不用加锁。
nonisolated final class RemoteEventInjector: RemoteDesktopInputSink, @unchecked Sendable {
    private struct PointerState: Sendable {
        var location: CGPoint
        var normalized: CGPoint? = nil
        var usingWindowTarget: Bool
    }

    /// 归一化坐标对应的那块范围（全局坐标）。整块显示器时不变；只看一个窗口时跟着窗口走（`updateBounds`）。
    private var bounds: CGRect
    private let source: CGEventSource? = RemoteEventInjector.makeSource()
    /// 按进程投递的目标。单窗口流时尽量建好；`alwaysUsesWindowTarget` 为 false 时仅在锁屏期间接管投递。
    private let windowTarget: RemoteWindowInputTarget?
    private let alwaysUsesWindowTarget: Bool
    private let isScreenLocked: @Sendable () -> Bool
    /// 上一次事件是否因锁屏借用了 `windowTarget`：解锁切回全局通道时顺手撤掉假激活态。
    private var usedLockedWindowTarget = false
    /// 按键按住或滚轮手势进行中锁定的通道（`true` = 按进程，`false` = 全局，`nil` = 空闲边界可重判）。
    private var pinnedWindowTarget: Bool?
    private var scrollGestureActive = false
    /// 走全局通道、只看一个窗口时，每次按下之前调一下（参数是按下的位置，全局坐标）。
    private let pressGuard: (@Sendable (CGPoint) -> Void)?
    /// 走全局通道、只看一个窗口时，发按键 / 文字 / 粘贴之前调一下，确保宿主机键盘焦点确实落在目标窗口上。
    private let keyGuard: (@Sendable () -> Void)?
    /// 全局输入通道的出口（测试换成记录器，免得真的去动这台机器的鼠标）。
    private let hidPost: @Sendable (CGEvent) -> Void
    /// 读取当前宿主机真实光标位置（测试可注入；生产为 nil，直接沿用新建 `scrollWheel` 事件自带的系统实时光标坐标）。
    private let currentCursor: @Sendable () -> CGPoint?
    private let now: @Sendable () -> UInt64
    /// 跨线程安全的光标位置与当前是否走按进程通道标记（供采集/发送线程读 `virtualPointer`）。
    private let pointerState: OSAllocatedUnfairLock<PointerState>
    private var reach: CGRect?
    /// 最近一次鼠标移动/点击的窗口归一化坐标（仅在无伸出菜单 `reach == nil` 时记录，用于让 `RemoteWindowInputTarget` 直接锚定真实未裁切的 `CGWindowBounds`）。
    private var lastNormalizedPointer: CGPoint?
    private var pressed: Set<UInt8> = []
    /// 按键编号取哪一段（`RemoteMouseEventNumber`）。
    private let numberBand: RemoteMouseEventNumber
    /// 这个注入器发过几次按下：当前这次按键的编号是 `numberBand.number(pressCount)`，之后的拖动与抬起沿用。
    private var pressCount: Int64 = 0
    /// 当前这次按键的连点次数与修饰键：拖动事件也要带上，和按下一致。
    private var clickState: Int64 = 1
    private var pressedFlags: CGEventFlags = []
    /// 像素滚动只收整数：小数部分攒起来，下一次一起发，慢速滚动才不会丢。
    private var scrollRemainder = CGPoint.zero
    /// 主控端源事件时间戳 → 被控端单调时间戳映射器（保住相邻帧 Δt，防止批处理与网络抖动扭曲 `NSScrollingAnimator` 初速度与惯性）。
    private var scrollClock = RemoteScrollClockMapper()
    /// 宿主机实体鼠标抢回控制权的位移阈值（全局点）。
    static let hostTakeoverThreshold: CGFloat = 6
    /// 刚注入过远端指针移动的飞行窗口（纳秒）：在此期间 `WindowServer` 共享内存光标可能尚未追上刚投递的 `.move`。
    private static let injectedMoveFlightNanos: UInt64 = 50_000_000
    private var lastInjectedMoveNanos: UInt64 = 0
    private var scrollAnchor: CGPoint?
    private var anchorNeedsLiveResync = false
    private var momentumSuppressed = false

    /// - Parameter numberBand: 按键编号取哪一段。给程序用的屏幕会话（computer use）和人的远程桌面各用
    ///   一个注入器、可能同时在动：编号取不同的段，系统才不会把两边的按下 / 抬起配成一组。
    init(display: RemoteDesktopDisplay, windowTarget: RemoteWindowInputTarget? = nil,
         alwaysUsesWindowTarget: Bool = true,
         isScreenLocked: @escaping @Sendable () -> Bool = { false },
         pressGuard: (@Sendable (CGPoint) -> Void)? = nil,
         keyGuard: (@Sendable () -> Void)? = nil,
         currentCursor: @escaping @Sendable () -> CGPoint? = { nil },
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         numberBand: RemoteMouseEventNumber = .desktop,
         hidPost: @escaping @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
        bounds = display.bounds
        self.numberBand = numberBand
        let initialLocation = CGPoint(x: display.bounds.midX, y: display.bounds.midY)
        let initialUsingWindow = windowTarget != nil && (alwaysUsesWindowTarget || isScreenLocked())
        pointerState = OSAllocatedUnfairLock(initialState: PointerState(
            location: initialLocation,
            usingWindowTarget: initialUsingWindow
        ))
        self.windowTarget = windowTarget
        self.alwaysUsesWindowTarget = alwaysUsesWindowTarget
        self.isScreenLocked = isScreenLocked
        let usesGlobalGuards = !(windowTarget != nil && alwaysUsesWindowTarget)
        self.pressGuard = usesGlobalGuards ? pressGuard : nil
        self.keyGuard = usesGlobalGuards ? keyGuard : nil
        self.currentCursor = currentCursor
        self.now = now
        self.hidPost = hidPost
    }

    /// 生产用的那一个：只看一个窗口时，`independent` 决定解锁期间走按进程投递还是全局通道加「先提到最前」；
    /// 锁屏期间全局通道的事件会掉进 `loginwindow`，只要能建出 `RemoteWindowInputTarget`，一律自动切按进程投递，解锁后自动恢复。
    @MainActor
    static func live(display: RemoteDesktopDisplay, independent: Bool,
                     numberBand: RemoteMouseEventNumber = .desktop) -> RemoteEventInjector {
        guard let windowID = display.windowID else {
            return RemoteEventInjector(display: display, numberBand: numberBand)
        }
        let target = RemoteWindowInputTarget.live(windowID: windowID, source: makeSource())
        if independent, let target {
            return RemoteEventInjector(display: display, windowTarget: target, alwaysUsesWindowTarget: true,
                                       numberBand: numberBand)
        }
        RemoteScreenLockStateCache.shared.refresh()
        return RemoteEventInjector(display: display, windowTarget: target, alwaysUsesWindowTarget: false,
                                   isScreenLocked: { RemoteScreenLockStateCache.shared.isLocked },
                                   pressGuard: { point in
                                       RemoteDesktopWindows.uncover(id: windowID, at: point)
                                   },
                                   keyGuard: {
                                       RemoteDesktopWindows.ensureKeyboardFocus(id: windowID)
                                   }, numberBand: numberBand)
    }

    private var currentLocation: CGPoint {
        pointerState.withLock { $0.location }
    }

    private func setLocation(_ point: CGPoint) {
        pointerState.withLock { $0.location = point }
    }

    private func setPointer(_ point: CGPoint, normalized: CGPoint?) {
        pointerState.withLock { state in
            state.location = point
            state.normalized = normalized
        }
    }

    /// 单次 `inject()` 入口只求值一次投递目标：
    /// - `alwaysUsesWindowTarget` 为 true 时恒走 `windowTarget`。
    /// - 按键按住或滚轮手势进行期间沿用 `pinnedWindowTarget`，绝不在手势中途切通道造成事件撕裂。
    /// - 仅在空闲边界重判 `isScreenLocked()`；从 `windowTarget` 切回全局通道时调一次 `windowTarget.finish()`。
    private func resolveWindowTarget(startsGesture: Bool = false) -> RemoteWindowInputTarget? {
        guard let windowTarget else { return nil }
        if alwaysUsesWindowTarget {
            pointerState.withLock { $0.usingWindowTarget = true }
            return windowTarget
        }
        let useWindow: Bool
        if let pinned = pinnedWindowTarget {
            useWindow = pinned
        } else {
            useWindow = isScreenLocked()
            if startsGesture || !pressed.isEmpty || scrollGestureActive {
                pinnedWindowTarget = useWindow
            }
        }
        if useWindow {
            usedLockedWindowTarget = true
            pointerState.withLock { $0.usingWindowTarget = true }
            return windowTarget
        }
        if usedLockedWindowTarget {
            usedLockedWindowTarget = false
            windowTarget.finish()
        }
        pointerState.withLock { $0.usingWindowTarget = false }
        return nil
    }

    private func unpinChannelIfIdle() {
        if pressed.isEmpty && !scrollGestureActive {
            pinnedWindowTarget = nil
        }
    }

    static func makeSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        // 帘幕模式靠这个标记认出「手机注入的事件」并放行，本机键鼠则拦掉。
        source?.userData = RemoteInjectedEvent.userDataTag
        return source
    }

    /// 按进程投递时（含非独立单窗口在锁屏期间接管投递）Mac 上的指针不动：手机上的指针画在我们自己记的位置。
    var virtualPointer: CGPoint? {
        guard windowTarget != nil else { return nil }
        return pointerState.withLock { state in
            (alwaysUsesWindowTarget || state.usingWindowTarget) ? state.location : nil
        }
    }

    /// 按进程投递时最近一次指针在窗口内的归一化坐标（0…1），供后台 AX 子树几何命中测试直接锚定 `AXWindow` 自身坐标。
    var virtualPointerNormalized: CGPoint? {
        guard windowTarget != nil else { return nil }
        return pointerState.withLock { state in
            (alwaysUsesWindowTarget || state.usingWindowTarget) ? state.normalized : nil
        }
    }

    func updateBounds(_ bounds: CGRect) {
        self.bounds = bounds
    }

    func updateReach(_ reach: CGRect?) { self.reach = reach }

    func setRemoteWindowFocused(_ focused: Bool) {
        windowTarget?.setRemoteFocused(focused)
    }

    func deactivateFakeWindowFocus() {
        windowTarget?.deactivateIfPrimed()
    }

    func reprimeFakeWindowFocus() {
        windowTarget?.reprimeIfRemoteFocused()
    }

    func invalidateWindowTargetCache() {
        windowTarget?.invalidateWindowCache()
    }

    func inject(_ input: RemoteDesktopInput) {
        switch input {
        case .move:
            let target = resolveWindowTarget()
            let event = mouseEvent(for: input)
            noteInjectedPointerMove(usingWindowTarget: target != nil)
            postMouse(event, phase: pressed.isEmpty ? .hover : .drag, target: target)
        case .button(_, let down, _, let x, let y, _):
            let target = resolveWindowTarget(startsGesture: down)
            if down, target == nil, let pressGuard {
                pressGuard(RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: bounds, reach: reach))
            }
            let event = mouseEvent(for: input)
            noteInjectedPointerMove(usingWindowTarget: target != nil)
            postMouse(event, phase: down ? .down : .up, target: target)
            unpinChannelIfIdle()
        case .scroll(let dx, let dy, let phase, let precise, let timestampNanos):
            let startsGesture = phase == .began || phase == .momentumBegan
            let target = resolveWindowTarget(startsGesture: startsGesture)
            if startsGesture { scrollGestureActive = true }
            injectScroll(dx: dx, dy: dy, phase: phase, precise: precise,
                         timestampNanos: timestampNanos, target: target)
            if phase == .ended || phase == .momentumEnded || phase == .none {
                scrollGestureActive = false
                unpinChannelIfIdle()
            }
        case .key(let code, let down, let modifiers):
            let target = resolveWindowTarget()
            if down, target == nil { keyGuard?() }
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            if let event { event.flags = Self.keyFlags(intrinsic: event.flags, modifiers: modifiers) }
            postKey(event, target: target)
        case .text(let text):
            let target = resolveWindowTarget()
            if target == nil { keyGuard?() }
            typeText(text, target: target)
        }
    }

    private func noteInjectedPointerMove(usingWindowTarget: Bool) {
        guard !usingWindowTarget else { return }
        lastInjectedMoveNanos = now()
        if scrollAnchor != nil {
            scrollAnchor = currentLocation
            anchorNeedsLiveResync = true
        }
    }

    /// 注入滚轮事件：
    /// - 独立窗口投递（`target != nil`）：写 `event.location = location` 后按进程投递，真实系统鼠标本来就不动。
    /// - 全局通道（`target == nil`）：**绝不能**调用 `event.location = location`（`SLEventSetLocation` 会清掉
    ///   `SLSEventRecord` 的「沿用当前实时光标、不回拽」位 `0x10`，导致惯性阶段以 120Hz 把宿主机实体鼠标强行拽回旧坐标而剧烈抖动）。
    ///   同时在惯性阶段监测宿主机实体鼠标位移：一旦宿主机在无远端移动时挪开鼠标，立即补一帧零增量 `.momentumEnded` 并截断剩余惯性。
    private func injectScroll(dx: Float, dy: Float, phase: RemoteScrollPhase,
                              precise: Bool, timestampNanos: UInt64?,
                              target: RemoteWindowInputTarget?) {
        if target == nil {
            switch phase {
            case .none, .began:
                momentumSuppressed = false
                scrollAnchor = nil
                anchorNeedsLiveResync = false
            case .changed, .ended, .momentumBegan:
                break
            case .momentum:
                if momentumSuppressed { return }
            case .momentumEnded:
                scrollRemainder = .zero
                scrollAnchor = nil
                anchorNeedsLiveResync = false
                if momentumSuppressed {
                    momentumSuppressed = false
                    return
                }
            }
        }

        guard let event = makeScrollEvent(dx: dx, dy: dy, phase: phase, precise: precise) else { return }
        let hostNow = now()
        let mappedTimestamp = scrollClock.map(clientNanos: timestampNanos, phase: phase, hostNow: hostNow)
        if let mappedTimestamp {
            event.timestamp = mappedTimestamp
        }

        let location = currentLocation
        if let target {
            event.location = location
            let actual = target.deliverScroll(event, at: location, normalized: reach == nil ? lastNormalizedPointer : nil,
                                              phase: phase, timestamp: mappedTimestamp)
            if actual != location { setLocation(actual) }
            return
        }

        let liveCursor = currentCursor() ?? event.location
        let inFlightMove = lastInjectedMoveNanos > 0 && hostNow &- lastInjectedMoveNanos < Self.injectedMoveFlightNanos
        if !inFlightMove && anchorNeedsLiveResync {
            scrollAnchor = liveCursor
            anchorNeedsLiveResync = false
        }
        switch phase {
        case .began:
            let anchor = inFlightMove ? location : liveCursor
            scrollAnchor = anchor
            anchorNeedsLiveResync = inFlightMove
            // 应用窗口走全局通道（关了独立键鼠）时：滚动起手同样先检查该点是否被别的 App 窗口遮挡，与点击共用提窗保护。
            pressGuard?(anchor)
        case .momentumBegan:
            if let anchor = scrollAnchor, !inFlightMove,
               hypot(liveCursor.x - anchor.x, liveCursor.y - anchor.y) > Self.hostTakeoverThreshold {
                momentumSuppressed = true
                scrollAnchor = nil
                anchorNeedsLiveResync = false
                scrollRemainder = .zero
                scrollGestureActive = false
                unpinChannelIfIdle()
                return
            }
            momentumSuppressed = false
            scrollAnchor = inFlightMove ? location : liveCursor
            anchorNeedsLiveResync = inFlightMove
        case .momentum:
            if let anchor = scrollAnchor {
                if !inFlightMove,
                   hypot(liveCursor.x - anchor.x, liveCursor.y - anchor.y) > Self.hostTakeoverThreshold {
                    momentumSuppressed = true
                    scrollAnchor = nil
                    anchorNeedsLiveResync = false
                    scrollRemainder = .zero
                    scrollGestureActive = false
                    unpinChannelIfIdle()
                    postMomentumEnd()
                    return
                }
            } else {
                scrollAnchor = inFlightMove ? location : liveCursor
                anchorNeedsLiveResync = inFlightMove
            }
        case .none, .changed, .ended, .momentumEnded:
            break
        }

        post(event)
    }

    private func makeScrollEvent(dx: Float, dy: Float, phase: RemoteScrollPhase, precise: Bool) -> CGEvent? {
        if !precise {
            scrollRemainder = .zero
            let lineX = Self.clampScroll(CGFloat(dx))
            let lineY = Self.clampScroll(CGFloat(dy))
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                      wheel1: 0, wheel2: 0, wheel3: 0) else { return nil }
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
            // 先写整行 `DeltaAxis`（非零小数刻度按远离零取整保住 ±1，兼容只读整行的旧视图），再写 16.16 定点小数 `FixedPtDeltaAxis` 与回退像素 `PointDeltaAxis`。
            event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Self.nonZeroLineDelta(lineY))
            event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Self.nonZeroLineDelta(lineX))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(lineY))
            event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(lineX))
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Self.discretePointDelta(lineY))
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Self.discretePointDelta(lineX))
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            return event
        }

        // 连续像素滚动：非有限值或超出 Int32 的值转换时会直接崩掉整个 App，先夹住并累积亚像素余数。
        let total = CGPoint(x: Self.clampScroll(scrollRemainder.x + CGFloat(dx)),
                            y: Self.clampScroll(scrollRemainder.y + CGFloat(dy)))
        let wheelY = Int32(total.y.rounded(.towardZero)), wheelX = Int32(total.x.rounded(.towardZero))
        scrollRemainder = CGPoint(x: total.x - CGFloat(wheelX), y: total.y - CGFloat(wheelY))
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: wheelY, wheel2: wheelX, wheel3: 0) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        let (scrollPhase, momentumPhase) = Self.phases(phase)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        if phase == .ended || phase == .momentumEnded { scrollRemainder = .zero }
        return event
    }

    private static func nonZeroLineDelta(_ lines: CGFloat) -> Int64 {
        guard lines != 0 else { return 0 }
        let rounded = Int64(lines.rounded(.awayFromZero))
        return rounded != 0 ? rounded : (lines > 0 ? 1 : -1)
    }

    private static func discretePointDelta(_ lines: CGFloat) -> Int64 {
        guard lines != 0 else { return 0 }
        let pixels = Int64((lines * 10).rounded(.awayFromZero))
        return pixels != 0 ? pixels : (lines > 0 ? 1 : -1)
    }

    private func postMomentumEnd() {
        guard let end = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                wheel1: 0, wheel2: 0, wheel3: 0) else { return }
        end.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        let (scrollPhase, momentumPhase) = Self.phases(.momentumEnded)
        end.setIntegerValueField(.scrollWheelEventScrollPhase, value: scrollPhase)
        end.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
        post(end)
    }

    func releaseButtons() {
        let target = resolveWindowTarget()
        let location = currentLocation
        for button in pressed.compactMap(RemoteMouseButton.init(rawValue:)) {
            let (type, cgButton) = Self.buttonEvent(button, down: false)
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                                mouseButton: cgButton)
            stampPress(event, flags: pressedFlags)
            postMouse(event, phase: .up, target: target)
        }
        pressed = []
        scrollGestureActive = false
        pinnedWindowTarget = nil
        // 停流时调的：顺手把「让目标以为自己是当前 App」撤掉。
        if alwaysUsesWindowTarget || usedLockedWindowTarget {
            usedLockedWindowTarget = false
            windowTarget?.finish()
        }
        pointerState.withLock { $0.usingWindowTarget = windowTarget != nil && alwaysUsesWindowTarget }
    }

    /// 指针移动 / 按键对应的鼠标事件（不投递），并更新按键状态。其余输入返回 nil。
    func mouseEvent(for input: RemoteDesktopInput) -> CGEvent? {
        switch input {
        case .move(let x, let y):
            lastNormalizedPointer = (reach == nil && x.isFinite && y.isFinite) ? CGPoint(x: CGFloat(x), y: CGFloat(y)) : nil
            let point = RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: bounds, reach: reach)
            setPointer(point, normalized: lastNormalizedPointer)
            let (type, button) = dragType()
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                mouseButton: button)
            if !pressed.isEmpty { stampPress(event, flags: pressedFlags) }
            return event
        case .button(let button, let down, let clicks, let x, let y, let modifiers):
            lastNormalizedPointer = (reach == nil && x.isFinite && y.isFinite) ? CGPoint(x: CGFloat(x), y: CGFloat(y)) : nil
            let point = RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: bounds, reach: reach)
            setPointer(point, normalized: lastNormalizedPointer)
            let flags = Self.flags(modifiers)
            if down {
                // 另一个键已按着时（左键拖动中再按右键）不开新的一组：抬起要和最早那次按下配对。
                if pressed.isEmpty { pressCount += 1 }
                pressed.insert(button.rawValue)
                clickState = Int64(max(1, clicks))
                pressedFlags = flags
            } else {
                pressed.remove(button.rawValue)
            }
            let (type, cgButton) = Self.buttonEvent(button, down: down)
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point,
                                mouseButton: cgButton)
            stampPress(event, flags: flags)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clicks)))
            return event
        case .scroll, .key, .text:
            return nil
        }
    }

    private func stampPress(_ event: CGEvent?, flags: CGEventFlags) {
        event?.setIntegerValueField(.mouseEventNumber, value: numberBand.number(pressCount))
        event?.setIntegerValueField(.mouseEventClickState, value: clickState)
        event?.flags = flags
    }

    /// 写剪贴板再按 ⌘V。图片按原始格式放（PNG / JPEG 各自的 UTI），收图的 app 自己挑能读的；
    /// 不转 TIFF——几 MB 的截图转一次要上百毫秒，而这里是连接队列。
    func paste(_ content: RemoteDesktopPaste) {
        switch content {
        case .text(let text):
            RemotePasteboard.write(text: text)
        case .png(let data):
            RemotePasteboard.write(TerminalImage(format: .png, data: data))
        case .jpeg(let data):
            RemotePasteboard.write(TerminalImage(format: .jpeg, data: data))
        }
        pressPaste()
    }

    /// 文件按「文件」放进剪贴板（同在访达里拷贝）：聊天、邮件、访达这类 app 粘贴出来就是这个视频。
    func pasteFile(at url: URL) {
        RemotePasteboard.write(file: url)
        pressPaste()
    }

    func globalPoint(x: Float, y: Float) -> CGPoint? {
        RemoteDesktopGeometry.globalPoint(x: x, y: y, displayBounds: bounds, reach: reach)
    }

    func pressPaste() {
        let target = resolveWindowTarget()
        if target == nil { keyGuard?() }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: RemoteKeyMap.Key.v, keyDown: down)
            if let event { event.flags = Self.keyFlags(intrinsic: event.flags, modifiers: .command) }
            postKey(event, target: target)
        }
    }

    /// 按 Unicode 直接注入（绕开 Mac 当前的输入法 / 键盘布局）。一个事件最多带 20 个 UTF-16 单元。
    private func typeText(_ text: String, target: RemoteWindowInputTarget?) {
        var units = Array(text.utf16)
        while !units.isEmpty {
            var chunk = Array(units.prefix(20))
            // 别把代理对切成两半。
            if chunk.count == 20, let last = chunk.last, UTF16.isLeadSurrogate(last) { chunk.removeLast() }
            units.removeFirst(chunk.count)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.flags = []
                chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
                postKey(event, target: target)
            }
        }
    }

    private func dragType() -> (CGEventType, CGMouseButton) {
        if pressed.contains(RemoteMouseButton.left.rawValue) { return (.leftMouseDragged, .left) }
        if pressed.contains(RemoteMouseButton.right.rawValue) { return (.rightMouseDragged, .right) }
        if pressed.contains(RemoteMouseButton.other.rawValue) { return (.otherMouseDragged, .center) }
        return (.mouseMoved, .left)
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        hidPost(event)
    }

    private func postMouse(_ event: CGEvent?, phase: RemoteWindowInputTarget.MousePhase, target: RemoteWindowInputTarget?) {
        guard let event else { return }
        if let target {
            let actual = target.deliverMouse(event, at: currentLocation,
                                             normalized: reach == nil ? lastNormalizedPointer : nil,
                                             phase: phase)
            if actual != currentLocation { setLocation(actual) }
        } else {
            post(event)
        }
    }

    private func postKey(_ event: CGEvent?, target: RemoteWindowInputTarget?) {
        guard let event else { return }
        if let target { target.deliverKey(event) } else { post(event) }
    }

    static func buttonEvent(_ button: RemoteMouseButton, down: Bool) -> (CGEventType, CGMouseButton) {
        switch button {
        case .left: return (down ? .leftMouseDown : .leftMouseUp, .left)
        case .right: return (down ? .rightMouseDown : .rightMouseUp, .right)
        case .other: return (down ? .otherMouseDown : .otherMouseUp, .center)
        }
    }

    static func flags(_ modifiers: RemoteKeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    /// 按键事件的标志：修饰键 + 这个键自带的标志。`CGEvent` 给方向键自带 fn 与小键盘、给 F 键与
    /// home / end / 翻页 / 向前删除自带 fn，和真键盘一样；系统快捷键是连这些一起登记的（⌃← 切换桌面
    /// 登记成 ⌃fn←），只填修饰键会对不上，按了没反应。
    static func keyFlags(intrinsic: CGEventFlags, modifiers: RemoteKeyModifiers) -> CGEventFlags {
        intrinsic.intersection([.maskSecondaryFn, .maskNumericPad]).union(flags(modifiers))
    }

    /// 单次滚动像素上限：远大于任何真实手势，又远小于 Int32 上限。
    static func clampScroll(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return min(max(value, -100_000), 100_000)
    }

    /// 手势阶段 → (`scrollPhase`, `momentumPhase`)。前者取 `CGScrollPhase`（began 1 / changed 2 / ended 4），
    /// 它和 `NSEvent.Phase` 的位值不同：写 4 时 app 读到的是 ended。后者取 `CGMomentumScrollPhase`
    /// （begin 1 / continue 2 / end 3）。
    static func phases(_ phase: RemoteScrollPhase) -> (Int64, Int64) {
        switch phase {
        case .none: return (0, 0)
        case .began: return (1, 0)
        case .changed: return (2, 0)
        case .ended: return (4, 0)
        case .momentumBegan: return (0, 1)
        case .momentum: return (0, 2)
        case .momentumEnded: return (0, 3)
        }
    }
}
