import AppKit
import CoreVideo
import QuartzCore
import MarkdownCore

/// 会话记录 Metal 文档（`AgentTranscriptMetalView`）的画帧循环：显示器每刷新一次，在显示链接的线程上画一帧，不占主线程。
/// 只 Mac。改写自上游 markdown-preview 的 `NativeRenderLoop`（MIT，`vendor/markdown-core/LICENSE`），去掉了键盘滚动的动画、
/// 不等刷新的「早一帧」：原型只要「主线程说要哪个位置的一帧，显示链接的线程画最新的那个」。
///
/// - 时钟用 `CVDisplayLink`：AppKit 给视图的显示链接在 120 Hz 的屏上只有 60 次（上游实测）。
/// - 主线程上要和窗口一起出现的一帧（第一帧、改尺寸）走 `frameNow`，跟着主线程这一轮的 Core Animation 事务上屏；
///   这一轮结束前链接不画（否则新的一帧先上屏、又被旧的盖掉）。
nonisolated final class AgentTranscriptRenderLoop: @unchecked Sendable {
    /// 画完一帧、排版变了（核心排了没排过的部分），在主线程上调。
    nonisolated(unsafe) var didChangeLayout: (@MainActor () -> Void)?
    /// 画完一帧、核心要图片（行内图的尺寸或像素），在主线程上调；一次没答完之前不重复派。
    nonisolated(unsafe) var wantsImages: (@MainActor () -> Void)?
    nonisolated(unsafe) private var imagesPending = false

    private static let idleTicksBeforeStop = 30

    nonisolated(unsafe) private let ctx: UnsafeMutableRawPointer?
    nonisolated(unsafe) private var link: CVDisplayLink?
    private let queue = DispatchQueue(label: "uterm.transcript-metal", qos: .userInteractive)

    private let lock = NSLock()
    // 下面这些在 `lock` 里读写。
    nonisolated(unsafe) private var scrollY = 0.0
    nonisolated(unsafe) private var wantsFrame = false
    nonisolated(unsafe) private var isRunning = false
    nonisolated(unsafe) private var idleTicks = 0
    nonisolated(unsafe) private var windowFramePending = false
    nonisolated(unsafe) private var lastRevision = -1
    /// 最后画完的那一帧的位置；每帧画了多久（毫秒，最近 4096 帧）。测试用。
    nonisolated(unsafe) private var drawnY = Double.nan
    nonisolated(unsafe) private var durations: [Double] = []
    /// 一整帧从取位置到画完都拿着：链接的一帧和主线程的一帧不同时画。
    private let frameLock = NSLock()

    init(ctx: UnsafeMutableRawPointer?) {
        self.ctx = ctx
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        self.link = link
        if let link {
            CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, _, _, _ in
                self?.tick()
                return kCVReturnSuccess
            }
        }
    }

    func setDisplay(_ display: CGDirectDisplayID) {
        guard let link else { return }
        CVDisplayLinkSetCurrentCGDisplay(link, display)
    }

    /// 停下，等正在画的那一帧。返回后这个循环不再碰核心。不能在链接的线程上调。
    func stop() {
        lock.lock()
        isRunning = false
        wantsFrame = false
        lock.unlock()
        if let link { CVDisplayLinkStop(link) }
        queue.sync {}
    }

    /// 把画面还给系统（看不见的视图）。在自己的队列上：它要等正在画的那一帧。
    func releaseDrawables() {
        queue.async { [ctx] in autoreleasepool { mdcore_release_drawables(ctx) } }
    }

    /// 下一次刷新画这个位置的一帧；还没画的旧请求被新的替掉。
    func requestFrame(at y: Double) {
        lock.lock()
        scrollY = y
        wantsFrame = true
        lock.unlock()
        start()
    }

    /// 画面已经是这个位置、没有等着画的帧（测试读回像素前等它）。
    func hasDrawn(at y: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !wantsFrame && !windowFramePending && abs(drawnY - y) < 0.5
    }

    /// 取走记下的每帧耗时（毫秒）。
    func takeDrawDurations() -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        let taken = durations
        durations = []
        return taken
    }

    private func record(y: Double, since start: CFTimeInterval) {
        let ms = (CACurrentMediaTime() - start) * 1000
        lock.lock()
        drawnY = y
        if durations.count >= 4096 { durations.removeFirst(1024) }
        durations.append(ms)
        lock.unlock()
    }

    /// 在主线程上马上画一帧（先跑 `before`，它可以给出要画的位置），跟着这一轮的事务上屏。返回画的位置。
    @discardableResult
    func frameNow(at offset: Double, before: (() -> Double?)? = nil) -> Double {
        dispatchPrecondition(condition: .onQueue(.main))
        frameLock.lock()
        lock.lock()
        wantsFrame = false
        lock.unlock()
        let y = before?() ?? offset
        lock.lock()
        scrollY = y
        lock.unlock()
        let start = CACurrentMediaTime()
        autoreleasepool { mdcore_draw_with_window(ctx, y) }
        record(y: y, since: start)
        lock.lock()
        let firstOfTurn = !windowFramePending
        windowFramePending = true
        lastRevision = mdcore_layout_revision(ctx)
        lock.unlock()
        frameLock.unlock()
        if firstOfTurn { resumeAfterTransaction() }
        noteImageRequests()
        return y
    }

    /// 主线程这一轮结束（Core Animation 的事务发出去之后）再让链接画。
    private func resumeAfterTransaction() {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_001) { [weak self] _, _ in
            guard let self else { return }
            lock.lock()
            windowFramePending = false
            let wanted = wantsFrame
            lock.unlock()
            if wanted { start() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func start() {
        lock.lock()
        let wasRunning = isRunning
        isRunning = true
        idleTicks = 0
        lock.unlock()
        guard let link else {
            queue.async { [self] in tick() }
            return
        }
        if !wasRunning { CVDisplayLinkStart(link) }
    }

    /// 显示器的一次刷新（链接的线程）。
    private func tick() {
        frameLock.lock()
        defer { frameLock.unlock() }
        lock.lock()
        let wanted = wantsFrame
        if wanted, windowFramePending {
            lock.unlock()
            return
        }
        guard wanted, isRunning else {
            idleTicks += 1
            let stops = isRunning && idleTicks == Self.idleTicksBeforeStop
            lock.unlock()
            if stops { DispatchQueue.main.async { [weak self] in self?.stopIfIdle() } }
            return
        }
        lock.unlock()
        // 先等一个空着的画面，再取位置：合成器卡了一下之后，画的是现在的位置。
        guard autoreleasepool(invoking: { mdcore_wait_for_drawable(ctx) }) else {
            if link == nil { DispatchQueue.main.async { [weak self] in self?.start() } }
            return
        }
        lock.lock()
        guard wantsFrame, isRunning else {
            lock.unlock()
            return
        }
        wantsFrame = false
        idleTicks = 0
        let y = scrollY
        lock.unlock()
        let start = CACurrentMediaTime()
        autoreleasepool { mdcore_draw(ctx, y) }
        record(y: y, since: start)
        let revision = mdcore_layout_revision(ctx)
        lock.lock()
        let changed = revision != lastRevision
        lastRevision = revision
        lock.unlock()
        noteImageRequests()
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in self?.didChangeLayout?() }
    }

    /// 核心要图片就到主线程上去答（画帧之后看；同一时刻只派一次）。
    func noteImageRequests() {
        guard mdcore_wants_images(ctx) else { return }
        lock.lock()
        let first = !imagesPending
        imagesPending = true
        lock.unlock()
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            lock.lock()
            imagesPending = false
            lock.unlock()
            wantsImages?()
        }
    }

    private func stopIfIdle() {
        lock.lock()
        let idle = isRunning && !wantsFrame
        if idle { isRunning = false } else { idleTicks = 0 }
        lock.unlock()
        if idle, let link { CVDisplayLinkStop(link) }
    }
}
