//
//  TerminalSurfaceCoordinator.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import DisplayLink
import Foundation
import GhosttyKit
import QuartzCore

/// Shared terminal surface lifecycle, metrics sync, font-size tracking, and display-link rendering
/// owned by both UIKit and AppKit platform views.
@MainActor
final class TerminalSurfaceCoordinator {
    weak var delegate: (any TerminalSurfaceViewDelegate)? {
        didSet { bridge.delegate = delegate }
    }

    var controller: TerminalController? {
        didSet {
            guard controller !== oldValue else { return }
            rebuildIfReady(removingBridgeFrom: oldValue)
        }
    }

    var configuration: TerminalSurfaceOptions = .init() {
        didSet {
            if configuration.scrollBehavior != oldValue.scrollBehavior {
                applyScrollBehavior()
            }
            guard !configuration.isEquivalent(to: oldValue) else { return }
            rebuildIfReady()
        }
    }

    var surface: TerminalSurface?
    // Tracks the session bound to the live surface; `configuration` already holds the new backend during rebuild.
    private var surfaceSession: InMemoryTerminalSession?
    let bridge = TerminalCallbackBridge()
    lazy var scrollSettler = TerminalSmoothScrollSettler { [weak self] in self?.surface }

    // MARK: - Platform Hooks

    var isAttached: () -> Bool = { false }
    var displayLinkContext: DisplayLinkContext = .main {
        didSet { displayLink?.context = displayLinkContext }
    }

    var scaleFactor: () -> Double = { 2.0 }
    var viewSize: () -> (width: Double, height: Double) = { (0, 0) }
    var platformSetup: ((inout ghostty_surface_config_s) -> Void)?
    var onMetricsUpdate: (() -> Void)?
    var onCellSizeDidChange: (() -> Void)?
    var onMouseShape: ((ghostty_action_mouse_shape_e) -> Void)?
    /// uTerm 本地补丁：surface 建好 / 拆掉、视图按自己的尺寸算出了新网格。和 `TerminalSurfaceLifecycleDelegate` /
    /// `TerminalSurfaceGridResizeDelegate` 同一时刻发出，但不经 delegate：宿主靠它们决定什么时候往 surface 里灌字节，
    /// 不能因为 delegate 被换成别的对象（只关心滚动条、标题的）就收不到。
    var onSurfaceAttached: (() -> Void)?
    var onSurfaceDetached: (() -> Void)?
    var onGridMetrics: ((TerminalGridMetrics) -> Void)?
    /// uTerm 本地补丁：见 `TerminalSurface.sendsCommandChords`；之后建的 surface 也带上。
    var sendsCommandChords: (() -> Bool)? {
        didSet { surface?.sendsCommandChords = sendsCommandChords }
    }
    /// uTerm 本地补丁：surface 一直保持聚焦，不跟着视图的焦点走。Ghostty 的 surface 焦点同时管两件事——失焦时光标画成
    /// 空心框（`renderer/cursor.zig`），以及给开了 DEC 1004 的程序报 focus in / out；iOS 上收起键盘后用户还在看这个终端，
    /// 光标不该变空心（换引擎之前的行为），所以 surface 一直聚焦（新 surface 出生就是聚焦的），1004 由宿主照自己的规则报。
    /// 视图焦点变化仍照常通知 delegate；拆 surface 时也不再先报失焦。默认关（Mac 失焦画空心是对的）。
    var keepsSurfaceFocused = false {
        didSet { if keepsSurfaceFocused { surface?.setFocus(true) } }
    }
    /// uTerm 本地补丁：这个 surface 自己的 `adjust-cell-height`（物理像素），0 = 跟 app 的配置。见
    /// `TerminalSurfaceCoordinator+CellHeight.swift`。surface 重建、app 的配置整份推下来时归 0（新配置里没有这一项）。
    var cellHeightAdjustment = 0
    /// 正在把这个 surface 自己的配置推给它（`ghostty_surface_update_config` 里同步发的 CONFIG_CHANGE 是自己引起的）。
    var isApplyingSurfaceConfig = false
    /// Called after each render tick so platform views can correct transient IOSurfaceLayer scale/frame drift.
    var onPostRender: (() -> Void)?

    private var lastMetrics: TerminalViewportMetrics?
    /// Tracked live font size (Ghostty has no getter); nil while no surface exists so every build notifies its starting size.
    var fontSize: TerminalFontSize?
    /// Last view size (points) sent to the surface; lags live bounds during resize throttling so sublayers don't stretch stale pixels.
    private(set) var syncedViewSize: (width: Double, height: Double)?
    private(set) var syncedScale: Double?

    private var isDisplayVisible = true
    /// Last visibility declared by SwiftUI (`TerminalViewState.isSurfaceVisible`) so updates don't overwrite imperative toggles.
    var hostDeclaredDisplayVisible: Bool?
    private var isWindowVisible = true
    private var isApplicationActive = true
    private var pendingImmediateTick = true
    /// uTerm 本地补丁：这次 tick 要不要在主线程同步整帧重画（`ghostty_surface_draw` = drawFrame(sync: true)：
    /// 等空闲帧、编码、commit、waitUntilCompleted 等 GPU 画完）。尺寸 / 度量 / 可见性 / 选区这些宿主侧变化要（渲染线程不知道
    /// 它们，或者要同步出帧防拉伸）；引擎的 wakeup 不要：wakeup 是 app 邮箱里来了消息（标题、滚动条……），这些变化渲染线程
    /// 自己知道、自己会画。真机甩动时每跨一行渲染器就往邮箱推一条滚动条消息 → wakeup → 下一拍主线程同步重画一整帧，
    /// 实测每次 1.4–2.2 ms、最长 5.5 ms，还要等 GPU，GPU 一忙就把主线程拖过一拍（user 日志里的晚交帧和惯性 link 跳拍）。
    private var pendingSyncDraw = true

    /// uTerm 本地补丁：建过几个 surface。新对象可能落在刚释放的那个的地址上，按对象认「是不是换了 surface」不可靠。
    private(set) var surfaceGeneration = 0

    /// uTerm 本地补丁：引擎 wakeup（app 邮箱里来了标题、滚动条这类消息）触发的 tick 要不要也在主线程同步整帧重画。
    /// 按平台定死，不是开关：
    /// - iOS：要。不画的话（渲染线程自己会画这些变化）真机上滚动发糊；滚动手感是按同步重画验收的。
    /// - Mac：不要。主线程白画一帧还拿着 draw_mutex 挡渲染线程，Mac 上没有 iOS 那个观感问题。
    #if os(macOS)
        static let wakeupDrawsSynchronously = false
    #else
        static let wakeupDrawsSynchronously = true
    #endif

    /// uTerm 本地补丁：这次 wakeup 先不在主线程同步重画（iOS 的视图在系统滚动动着时返回 true：手指拖着、减速、回弹、对齐）。
    /// 滚动的每一步由渲染线程自己画；慢慢拖时每跨一行来一次 wakeup，下一拍的同步重画要等渲染线程手上那一帧
    /// （Duo 内屏实测 8.4 ms ≈ 一拍），主线程被占满一拍，那一帧画面不动、下一帧补两步（`GhosttySlowDragFrameTests`）。
    /// 停下之后的 wakeup 照旧同步重画。
    var wakeupDefersSyncDraw: () -> Bool = { false }

    // Paces renders to vsync (60–120 Hz) and pauses after idle frames; kept alive once created because a view-bound link adds a hidden subview.
    private var displayLink: DisplayLink?
    private var idleFrameCount = 0
    private static let displayLinkFrameRateRange = DisplayLinkFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    private static let idleFramesBeforeRelease = 30

    private static let resizeThrottleOverride: TimeInterval? = {
        guard let raw = ProcessInfo.processInfo.environment["GHOSTTY_SURFACE_RESIZE_THROTTLE_MS"],
              let ms = Double(raw), ms >= 0
        else { return nil }
        return ms / 1000
    }()

    /// Live override set by platform views without triggering a surface rebuild; nil falls back to `configuration.resizeThrottleMilliseconds`.
    var resizeThrottleInterval: TimeInterval?

    private var effectiveResizeThrottle: TimeInterval {
        if let override = Self.resizeThrottleOverride { return override }
        if let interval = resizeThrottleInterval { return interval }
        return max(0, configuration.resizeThrottleMilliseconds) / 1000
    }

    private var resizeThrottleArmed = false
    private var resizeThrottleTrailing = false
    private var resizeThrottleGeneration = 0
    private var pendingRebuild = false

    init() {
        bridge.onCellSizeChange = { [weak self] width, height in
            self?.handleCellSizeChange(width: width, height: height)
        }
        bridge.onRenderRequest = { [weak self] in
            self?.requestImmediateTick()
        }
        bridge.onMouseShape = { [weak self] shape in
            self?.onMouseShape?(shape)
        }
        bridge.onConfigChange = { [weak self] in
            guard let self else { return }
            // uTerm 本地补丁：不是自己推的配置 = app 的配置整份推下来了，里面没有这个 surface 的行高调整。
            if !isApplyingSurfaceConfig { cellHeightAdjustment = 0 }
            reloadFontSizeConfiguration()
        }
    }

    func requestImmediateTick(syncDraw: Bool = true) {
        // uTerm 本地补丁：系统滚动动着时引擎的 wakeup 就地 refresh，不开 display link（见 `wakeupDefersDisplayLink`）。
        if !syncDraw, canRenderFrame, wakeupDefersDisplayLink() {
            deferWakeupTick()
            return
        }
        pendingImmediateTick = true
        // uTerm 本地补丁：系统滚动动着时，引擎 wakeup 的 tick 不 refresh——滚动的每一步引擎自己排了重画，这里再 refresh 就是
        // 同一个位置多画一帧（Duo 实测高速减速时九成的帧出两次），白占渲染线程和 GPU，拖长下一步那一帧画完的时间。
        // 欠下的一次在滚动停下后补（`tick` 的空转分支）。
        let moving = !syncDraw && wakeupDefersSyncDraw()
        if moving { owesRefresh = true } else { pendingRefresh = true }
        if syncDraw || (Self.wakeupDrawsSynchronously && !moving) { pendingSyncDraw = true }
        ensureDisplayLink()
    }

    /// uTerm 本地补丁：下一次 tick 要不要 refresh；滚动途中欠下的一次 refresh。
    private var pendingRefresh = true
    private var owesRefresh = false

    /// uTerm 本地补丁：这次 wakeup 不开 display link（iOS 的视图在系统滚动动着时返回 true，`UTermScrollTrace.scrollWakeupSyncDraw`
    /// 为 `.deferWhileMoving` 时）。link 一开就按 120 Hz 要帧：UIKit 的减速慢下来以后自己降到 60 Hz，每跨一行的 wakeup 把屏幕
    /// 拽回 120 Hz 两拍，那两拍里 UIKit 只写一次 contentOffset，有一拍画面不动——一帧停 25 ms 夹在 16.7 ms 的帧中间
    ///（Duo 上按换屏表量的，`GhosttyFlickFrameTests` 的上玻璃模式）。wakeup 本身的 app tick 在 `handleWakeup` 里已经做了，
    /// 这里只差 refresh；滚动的每一步渲染线程自己画。停下之后补一次正常的 tick（`flushDeferredWakeupTick`）。
    var wakeupDefersDisplayLink: () -> Bool = { false }
    private var hasDeferredWakeupTick = false
    /// 这一串推迟从什么时候开始的（`flushDeferredWakeupTick` 的上限从这里算）。
    private var deferredWakeupSince: CFTimeInterval = 0
    /// 推迟最多这么久：到点不管还在不在滚，轮询都结束、补一次 tick（还在滚就就地 tick、不开 link；停了就走平常那条路）；
    /// 再来的 wakeup 重新开始算。宿主判断「在滚」出了错，也只是多 1 s 没同步重画，不会一直推迟下去。
    static let deferredWakeupLimit: CFTimeInterval = 1.0

    private func deferWakeupTick() {
        UTermScrollTrace.record("wakeup-deferred", 1)
        surface?.refresh()
        onPostRender?()
        // 已经开着、手上没有要画的：当场停掉，不等 30 个空帧（那 250 ms 里屏幕还被它钉在 120 Hz）。
        if !pendingImmediateTick { stopDisplayLink() }
        guard !hasDeferredWakeupTick else { return }
        hasDeferredWakeupTick = true
        deferredWakeupSince = CACurrentMediaTime()
        flushDeferredWakeupTick()
    }

    /// 滚动还在动就 50 ms 后再看；停了（或推迟满 `deferredWakeupLimit`）就按平常那样补一次 wakeup 的 tick
    ///（该同步重画的照旧同步重画）。视图没了就停。
    private func flushDeferredWakeupTick() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, hasDeferredWakeupTick else { return }
            UTermScrollTrace.record("wakeup-poll", 1)
            let stillMoving = wakeupDefersDisplayLink()
            if stillMoving, CACurrentMediaTime() - deferredWakeupSince < Self.deferredWakeupLimit {
                flushDeferredWakeupTick()
                return
            }
            hasDeferredWakeupTick = false
            pendingImmediateTick = true
            if stillMoving {
                // 到上限还在滚：就地 tick 一次收尾（不同步重画，滚动的画面渲染线程在画），不开 display link——开了就把
                // 屏幕从 60 Hz 拽回 120 Hz。再来的 wakeup 重新开始推迟、重新算上限。
                tick()
                return
            }
            if Self.wakeupDrawsSynchronously, !wakeupDefersSyncDraw() { pendingSyncDraw = true }
            ensureDisplayLink()
        }
    }

    /// Keeps the display link running at 120 Hz during UIKit scroll deceleration so frame pacing stays uniform.
    func holdDisplayLinkForScroll() {
        ensureDisplayLink()
    }

    func stopDisplayLink() {
        guard let displayLink, !displayLink.isPaused else { return }
        displayLink.isPaused = true
        idleFrameCount = 0
        TerminalDebugLog.log(.lifecycle, "display link released")
    }

    // MARK: - Surface Lifecycle

    func rebuildIfReady(removingBridgeFrom previousController: TerminalController? = nil) {
        // Keep the live surface across a temporary zero size (e.g. hidden pane) and defer the rebuild until a usable size returns.
        if surface != nil, previousController == nil, !hasValidViewSize {
            pendingRebuild = true
            let size = viewSize()
            TerminalDebugLog.log(.lifecycle, "surface kept: view size temporarily invalid \(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height))")
            return
        }
        pendingRebuild = false

        tearDownSurface(removingBridgeFrom: previousController ?? controller)
        guard let controller else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild skipped: missing controller")
            return
        }
        guard isAttached() else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild skipped: view detached")
            return
        }
        guard hasValidViewSize else {
            let size = viewSize()
            TerminalDebugLog.log(.lifecycle, "surface rebuild skipped: invalid view size=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height))")
            return
        }

        let scale = scaleFactor()
        TerminalDebugLog.log(.lifecycle, "surface rebuild scale=\(String(format: "%.2f", scale)) \(configuration.debugSummary)")
        let rawSurface = controller.createSurface(
            bridge: bridge,
            configuration: configuration,
            platformSetup: { [self] config in
                platformSetup?(&config)
                config.scale_factor = scale
            },
        )
        guard let rawSurface else {
            TerminalDebugLog.log(.lifecycle, "surface rebuild failed")
            return
        }

        bridge.rawSurface = rawSurface
        let newSurface = TerminalSurface(rawSurface)
        newSurface.sendsCommandChords = sendsCommandChords
        surface = newSurface
        surfaceGeneration += 1
        surfaceSession = configuration.inMemorySession
        newSurface.setOcclusion(effectiveSurfaceVisible)
        // Keep draining app wakeups while merely occluded so the mailbox never fills and blocks the IO thread; visibility gates rendering only.
        controller.addWakeupObserver(
            ObjectIdentifier(self),
            shouldProcess: { [weak self] in
                guard let self else { return false }
                return isApplicationActive && isAttached()
            },
            onWakeup: { [weak self] in
                self?.requestImmediateTick(syncDraw: false)
            },
        )
        TerminalDebugLog.log(.lifecycle, "surface rebuild succeeded")
        startFontSizeTracking(on: newSurface, controller: controller)
        applyScrollBehavior()
        newSurface.onPrecisionScroll = { [weak self] y in
            self?.scrollSettler.didScroll(up: y)
        }
        (delegate as? any TerminalSurfaceLifecycleDelegate)?.terminalDidAttachSurface(newSurface)
        onSurfaceAttached?()
        synchronizeMetrics()
        requestImmediateTick()
    }

    // MARK: - Scroll Behavior

    private func applyScrollBehavior() {
        let behavior = configuration.scrollBehavior
        surface?.setSmoothScrolling(behavior != .rowAtATime)
        scrollSettler.settlesAutomatically = behavior == .settlesOnRow
        if behavior == .settlesOnRow, !scrollSettler.isHeld {
            scrollSettler.release(followingTravel: false)
        }
    }

    var pointerRowOffsetPixels: Double {
        guard configuration.scrollBehavior == .restsAnywhere,
              let position = surface?.smoothScrollPosition(), position.isAvailable else { return 0 }
        return position.fraction
    }

    func settleScrollForPointer() {
        guard configuration.scrollBehavior != .restsAnywhere else { return }
        scrollSettler.settleNow()
    }

    // MARK: - Metrics

    func synchronizeMetrics() {
        if pendingRebuild, hasValidViewSize {
            pendingRebuild = false
            rebuildIfReady()
            return
        }
        guard effectiveResizeThrottle > 0 else {
            performMetricsSync()
            return
        }
        // Scale changes bypass the throttle so frames don't render at the old scale.
        if resizeThrottleArmed, scaleFactor() != syncedScale {
            performMetricsSync()
            return
        }
        guard !resizeThrottleArmed else {
            resizeThrottleTrailing = true
            return
        }
        // Arm only after a size actually reached the surface (ignores creation-time callbacks while surface is nil).
        guard performMetricsSync() else { return }
        armResizeThrottle()
    }

    private func armResizeThrottle() {
        resizeThrottleArmed = true
        let generation = resizeThrottleGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveResizeThrottle) { [weak self] in
            guard let self, generation == resizeThrottleGeneration else { return }
            resizeThrottleArmed = false
            guard resizeThrottleTrailing else { return }
            resizeThrottleTrailing = false
            guard performMetricsSync() else { return }
            armResizeThrottle()
        }
    }

    @discardableResult
    private func performMetricsSync() -> Bool {
        guard let surface else {
            TerminalDebugLog.log(.metrics, "synchronizeMetrics skipped: missing surface")
            return false
        }
        let scale = scaleFactor()
        let size = viewSize()
        guard size.width > 0, size.height > 0 else {
            TerminalDebugLog.log(.metrics, "synchronizeMetrics skipped: invalid view size=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height))")
            return false
        }
        let pixelWidth = UInt32((size.width * scale).rounded(.down))
        let pixelHeight = UInt32((size.height * scale).rounded(.down))
        guard pixelWidth > 0, pixelHeight > 0 else {
            TerminalDebugLog.log(.metrics, "synchronizeMetrics skipped: invalid pixel size=\(pixelWidth)x\(pixelHeight)")
            return false
        }

        TerminalDebugLog.log(.metrics, "sync view=\(String(format: "%.2f", size.width))x\(String(format: "%.2f", size.height)) scale=\(String(format: "%.2f", scale)) pixels=\(pixelWidth)x\(pixelHeight)")
        surface.setContentScale(x: scale, y: scale)
        surface.setSize(width: pixelWidth, height: pixelHeight)
        syncedViewSize = size
        syncedScale = scale

        guard let surfaceSize = surface.size(), surfaceSize.columns > 0, surfaceSize.rows > 0 else {
            TerminalDebugLog.log(.metrics, "sync missing grid metrics after resize")
            onMetricsUpdate?()
            return true
        }
        let metrics = TerminalViewportMetrics(surfaceSize: surfaceSize, scale: scale)
        guard metrics != lastMetrics else {
            TerminalDebugLog.log(.metrics, "sync unchanged \(metrics.debugSummary)")
            onMetricsUpdate?()
            return true
        }

        lastMetrics = metrics
        TerminalDebugLog.log(.metrics, "sync updated \(metrics.debugSummary)")
        // PTY resize is dispatched solely by the IO thread's `receiveResizeCallback` (in phase with terminal reflow), never here.
        onGridMetrics?(surfaceSize)
        if let delegate = delegate as? any TerminalSurfaceGridResizeDelegate {
            delegate.terminalDidResize(surfaceSize)
        } else if let delegate = delegate as? any TerminalSurfaceResizeDelegate {
            delegate.terminalDidResize(columns: Int(surfaceSize.columns), rows: Int(surfaceSize.rows))
        }
        onMetricsUpdate?()
        return true
    }

    func fitToSize() {
        if surface == nil { rebuildIfReady() } else { synchronizeMetrics() }
        if surface != nil { requestImmediateTick() }
    }

    // MARK: - Visibility

    private func applyVisibilityChange() {
        surface?.setOcclusion(effectiveSurfaceVisible)
        if canRenderFrame { requestImmediateTick() } else { stopDisplayLink() }
    }

    func setDisplayVisible(_ visible: Bool) {
        guard isDisplayVisible != visible else {
            surface?.setOcclusion(effectiveSurfaceVisible)
            return
        }
        isDisplayVisible = visible
        applyVisibilityChange()
    }

    func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        applyVisibilityChange()
    }

    func setApplicationActive(_ active: Bool) {
        let changed = isApplicationActive != active
        isApplicationActive = active
        // Always re-stamp occlusion: a surface built between syncs may still hold its birth occlusion.
        surface?.setOcclusion(effectiveSurfaceVisible)
        if active {
            if changed { synchronizeMetrics() }
            renderImmediately()
        } else {
            stopDisplayLink()
        }
    }

    // MARK: - Frame Rendering

    func tick() {
        guard canRenderFrame else {
            stopDisplayLink()
            return
        }
        guard pendingImmediateTick else {
            // uTerm 本地补丁：滚动途中欠下的 refresh，停下之后补上。
            if owesRefresh, !wakeupDefersSyncDraw() {
                owesRefresh = false
                surface?.refresh()
            }
            idleFrameCount += 1
            if idleFrameCount >= Self.idleFramesBeforeRelease {
                stopDisplayLink()
            }
            return
        }
        idleFrameCount = 0
        pendingImmediateTick = false
        TerminalDebugLog.log(.render, "tick")
        // uTerm 测量打点：trace 关着时 mark() 返回 0，span 不记。
        var mark = UTermScrollTrace.mark()
        controller?.tick()
        UTermScrollTrace.span("tick-app", since: mark)
        if pendingRefresh {
            pendingRefresh = false
            owesRefresh = false
            mark = UTermScrollTrace.mark()
            surface?.refresh()
            UTermScrollTrace.span("tick-refresh", since: mark)
        }
        if pendingSyncDraw {
            pendingSyncDraw = false
            mark = UTermScrollTrace.mark()
            surface?.draw()
            UTermScrollTrace.span("tick-draw", since: mark)
        }
        onPostRender?()
    }

    // MARK: - Focus & Font Size

    func setFocus(_ focused: Bool) {
        requestImmediateTick()
        TerminalDebugLog.log(.lifecycle, "focus=\(focused)")
        // uTerm 本地补丁：见 `keepsSurfaceFocused`。
        surface?.setFocus(focused || keepsSurfaceFocused)
        (delegate as? any TerminalSurfaceFocusDelegate)?.terminalDidChangeFocus(focused)
    }

    func startFontSizeTracking(on surface: TerminalSurface, controller: TerminalController) {
        surface.onFontSizeAction = { [weak self] action in
            self?.applyFontSizeAction(action)
        }
        updateFontSize(TerminalFontSize(configured: controller.configuredFontSize, option: configuration.fontSize))
    }

    func applyFontSizeAction(_ action: TerminalFontSizeAction) {
        guard var next = fontSize else { return }
        next.apply(action)
        TerminalDebugLog.log(.actions, "font size action=\(action) points=\(next.points)")
        updateFontSize(next)
    }

    func reloadFontSizeConfiguration() {
        guard var next = fontSize, let controller else { return }
        next.reloadConfiguration(configured: controller.configuredFontSize)
        updateFontSize(next)
    }

    private func updateFontSize(_ next: TerminalFontSize) {
        let previous = fontSize?.points
        fontSize = next
        guard next.points != previous else { return }
        (delegate as? any TerminalSurfaceFontSizeDelegate)?.terminalDidChangeFontSize(next.points)
    }

    @discardableResult
    func applyPinchFontZoom(steps: Int) -> Bool {
        var changed = false
        for _ in 0 ..< abs(steps) {
            guard let size = fontSize?.points,
                  let action = TerminalPinchFontZoom.bindingAction(growing: steps > 0, from: size),
                  surface?.performBindingAction(action) == true
            else { break }
            changed = true
        }
        if changed { synchronizeMetrics() }
        return changed
    }

    #if DEBUG
        var testHooks_pendingRebuild: Bool { get { pendingRebuild } set { pendingRebuild = newValue } }
        var testHooks_throttleArmed: Bool { resizeThrottleArmed }
        var testHooks_throttleTrailing: Bool { resizeThrottleTrailing }
        var testHooks_throttleGeneration: Int { resizeThrottleGeneration }
        var testHooks_isWindowVisible: Bool { isWindowVisible }
        var testHooks_canRenderFrame: Bool { canRenderFrame }
        var testHooks_displayLinkIsRunning: Bool { displayLink.map { !$0.isPaused } ?? false }
    #endif

    // MARK: - Cleanup

    func freeSurface() {
        TerminalDebugLog.log(.lifecycle, "free surface")
        tearDownSurface(removingBridgeFrom: controller)
    }

    deinit {
        // Nonisolated deinit assumes main-actor isolation so teardown runs synchronously with exclusive access.
        MainActor.assumeIsolated {
            tearDownSurface(removingBridgeFrom: controller)
        }
    }

    private func tearDownSurface(removingBridgeFrom controller: TerminalController?) {
        TerminalDebugLog.log(.lifecycle, "tear down surface")
        stopDisplayLink()
        // Extend session lifetime past `surface.free()`: the IO thread holds unretained userdata until joined.
        let session = surfaceSession
        defer { withExtendedLifetime(session) {} }
        session?.clearSurface(ifMatches: surface?.rawValue)
        surfaceSession = nil
        controller?.removeWakeupObserver(ObjectIdentifier(self))
        // Deny pending clipboard confirmations before clearing rawSurface so waiting programs don't hang.
        bridge.denyAllPendingClipboardRequests()
        bridge.rawSurface = nil
        bridge.scrollbar = nil
        let hadSurface = surface != nil
        scrollSettler.cancel()
        // uTerm 本地补丁：一直聚焦的 surface 拆掉时不报失焦（见 `keepsSurfaceFocused`）。
        if !keepsSurfaceFocused { surface?.setFocus(false) }
        surface?.free()
        surface = nil
        fontSize = nil
        // uTerm 本地补丁：新 surface 从 app 的配置起步。
        cellHeightAdjustment = 0
        lastMetrics = nil
        syncedViewSize = nil
        syncedScale = nil
        resizeThrottleGeneration &+= 1
        resizeThrottleArmed = false
        resizeThrottleTrailing = false
        pendingImmediateTick = true
        // uTerm 本地补丁：上游这里是 `pendingDraw = true`（新 surface 的第一帧由主线程画）；我们的 tick 把它拆成了两项。
        pendingRefresh = true
        pendingSyncDraw = true
        controller?.remove(bridge)
        if hadSurface {
            // Drain queued IO-thread messages while the freed address is unallocated so they don't hit a reused surface.
            controller?.tick()
            (delegate as? any TerminalSurfaceLifecycleDelegate)?.terminalDidDetachSurface()
            onSurfaceDetached?()
        }
    }

    private func handleCellSizeChange(width: UInt32, height: UInt32) {
        TerminalDebugLog.log(.metrics, "cell size changed width=\(width) height=\(height)")
        synchronizeMetrics()
        requestImmediateTick()
        onCellSizeDidChange?()
    }

    private func ensureDisplayLink() {
        guard canRenderFrame else {
            stopDisplayLink()
            return
        }
        idleFrameCount = 0
        // uTerm 测量打点：display link 真的起来了（从停着到跑起来）。
        if displayLink?.isPaused ?? true { UTermScrollTrace.record("link-start", 1) }
        if let displayLink {
            guard displayLink.isPaused else { return }
            displayLink.isPaused = false
        } else {
            let link = DisplayLink(context: displayLinkContext, preferredFrameRateRange: Self.displayLinkFrameRateRange)
            link.delegate = self
            displayLink = link
        }
        TerminalDebugLog.log(.lifecycle, "display link acquired")
    }

    private var effectiveSurfaceVisible: Bool { isDisplayVisible && isWindowVisible && isApplicationActive }
    var canRenderFrame: Bool { effectiveSurfaceVisible && isAttached() }
    private var hasValidViewSize: Bool { let size = viewSize(); return size.width > 0 && size.height > 0 }

    private func renderImmediately() {
        guard canRenderFrame else {
            stopDisplayLink()
            return
        }
        pendingImmediateTick = true
        pendingSyncDraw = true
        tick()
        ensureDisplayLink()
    }
}

extension TerminalSurfaceCoordinator: DisplayLinkDelegate {
    func displayLink(_: DisplayLink, didUpdate _: DisplayLinkFrame) {
        tick()
    }
}
