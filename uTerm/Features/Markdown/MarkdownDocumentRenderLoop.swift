import Foundation
import MarkdownCore
import QuartzCore
#if os(macOS)
import CoreVideo
#endif

/// Metal 文档（`MarkdownDocumentView`：会话记录、文件预览）的画帧循环：显示器每刷新一次，在显示链接的线程上画一帧，不占主线程。
/// 两端共用。改写自上游 markdown-preview 的 `NativeRenderLoop`（MIT，`vendor/markdown-core/LICENSE`），去掉了键盘滚动的动画、
/// 不等刷新的「早一帧」：只要「主线程说要哪个位置的一帧，显示链接的线程画最新的那个」。
///
/// - 时钟（`MarkdownDisplayClock`）：Mac 用 `CVDisplayLink`（AppKit 给视图的显示链接在 120 Hz 的屏上只有 60 次，上游实测）；
///   iOS 用主线程上的 `CADisplayLink`，每一拍把画帧交给自己的队列（画帧要等空着的画面，不能占主线程）。
/// - 主线程上要和窗口一起出现的一帧（第一帧、改尺寸）走 `frameNow`，跟着主线程这一轮的 Core Animation 事务上屏；
///   这一轮结束前链接不画（否则新的一帧先上屏、又被旧的盖掉）。
nonisolated final class MarkdownDocumentRenderLoop: @unchecked Sendable {
    /// 画完一帧、排版变了（核心排了没排过的部分），在主线程上调。
    nonisolated(unsafe) var didChangeLayout: (@MainActor () -> Void)?
    /// 画完一帧、核心要图片（行内图的尺寸或像素），在主线程上调；一次没答完之前不重复派。
    nonisolated(unsafe) var wantsImages: (@MainActor () -> Void)?
    /// 测试用：记下每一帧画的位置（和画布层的 `frameLog` 是同一个，对上每个画面什么时候上屏）。
    nonisolated(unsafe) var frameLog: MarkdownDocumentFrameLog?
    nonisolated(unsafe) private var imagesPending = false
    /// 主线程上画了几帧（显示链接画的不算），测试用。
    nonisolated(unsafe) private(set) var mainThreadFrames = 0

    private static let idleTicksBeforeStop = 30

    nonisolated(unsafe) private let ctx: UnsafeMutableRawPointer?
    nonisolated(unsafe) private var link: MarkdownDisplayClock?
    private let queue = DispatchQueue(label: "uterm.markdown-metal", qos: .userInteractive)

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
        link = MarkdownDisplayClock(queue: queue)
        link?.onTick = { [weak self] in self?.tick() }
    }

    #if os(macOS)
    func setDisplay(_ display: CGDirectDisplayID) {
        link?.setDisplay(display)
    }
    #endif

    /// 停下，等正在画的那一帧。返回后这个循环不再碰核心。不能在链接的线程上调。
    func stop() {
        lock.lock()
        isRunning = false
        wantsFrame = false
        lock.unlock()
        link?.invalidate()
        queue.sync {}
    }

    /// 把画面还给系统（看不见的视图）。在自己的队列上：它要等正在画的那一帧。
    func releaseDrawables() {
        // 核心的句柄只在这条队列上用（见 `stop` 的 `queue.sync`），带过去是安全的。
        nonisolated(unsafe) let ctx = ctx
        queue.async { autoreleasepool { mdcore_release_drawables(ctx) } }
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

    /// 拿着画帧的锁问核心（排版、量高）：显示链接这时不画。
    func withCore<T>(_ body: () -> T) -> T {
        frameLock.lock()
        defer { frameLock.unlock() }
        return body()
    }

    /// 问位置的一遍（可能把视口里的字推走，`MarkdownReaderShift`）：中间不画，等着画的那一帧改画补过的位置。返回推走了多少。
    func keepingReader(viewTop: Double, viewHeight: Double, _ body: (inout MarkdownReaderShift) -> Void) -> Double {
        frameLock.lock()
        defer { frameLock.unlock() }
        var shift = MarkdownReaderShift(viewTop: viewTop, viewHeight: viewHeight)
        body(&shift)
        // 核心手里的位置是问之前取的，别让它照着还原（宿主自己补）。
        MarkdownCoreHandle(ctx: ctx).retakePlace(at: viewTop + shift.distance)
        if shift.distance != 0 {
            lock.lock()
            scrollY = viewTop + shift.distance
            lock.unlock()
        }
        return shift.distance
    }

    /// 主线程接下来要排几遍再画（`frameNow`）：等着画的那一帧不要了、正在画的等它画完，排到一半的不会先上屏。
    func dropRequestedFrame() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        wantsFrame = false
        lock.unlock()
        frameLock.lock()
        frameLock.unlock()
    }

    /// 在主线程上马上画一帧（先跑 `before`，它可以给出要画的位置），跟着这一轮的事务上屏。返回画的位置。
    @discardableResult
    func frameNow(at offset: Double, before: (() -> Double?)? = nil) -> Double {
        dispatchPrecondition(condition: .onQueue(.main))
        mainThreadFrames += 1
        frameLock.lock()
        lock.lock()
        wantsFrame = false
        lock.unlock()
        let y = before?() ?? offset
        lock.lock()
        scrollY = y
        lock.unlock()
        let start = CACurrentMediaTime()
        frameLog?.drew(y)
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
        if !wasRunning { link.start() }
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
        frameLog?.drew(y)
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
        if idle { link?.stop() }
    }
}

/// 画帧循环的时钟：显示器每刷新一次叫一次 `onTick`，不在主线程上。`start` / `stop` 在主线程上调。
#if os(macOS)
nonisolated private final class MarkdownDisplayClock: @unchecked Sendable {
    nonisolated(unsafe) var onTick: (() -> Void)?
    private let link: CVDisplayLink

    /// 没有显示器（建不出链接）为 nil：画帧循环改为请求一帧就在队列上画一帧。
    init?(queue: DispatchQueue) {
        guard let link = Self.calls.make() else { return nil }
        self.link = link
        Self.calls.setHandler(link) { [weak self] in self?.onTick?() }
    }

    func setDisplay(_ display: CGDirectDisplayID) { Self.calls.setDisplay(link, display) }
    func start() { Self.calls.start(link) }
    func stop() { Self.calls.stop(link) }
    /// 不再用了（画帧循环停下）。
    func invalidate() { Self.calls.stop(link) }

    // 一个没有状态的类型，谁读都一样。
    nonisolated(unsafe) private static let calls: any MarkdownDisplayLinkCalls.Type = MarkdownDisplayLinkLegacy.self
}

/// `CVDisplayLink` 的那几个调用。它在 macOS 15 标了弃用；替它的 `CADisplayLink` 只在加它的 run loop 上回调，
/// 而这里要的是一个不在主线程上的时钟（主线程忙着排版时画面照样跟着刷新走），换过去得另养一条带 run loop 的线程。
/// 换之前弃用的调用都收在这个协议的实现里：实现整个标成弃用，编译器就不为里面的每一处各报一次；
/// 外面经协议调，行为和直接调一样。
nonisolated private protocol MarkdownDisplayLinkCalls {
    static func make() -> CVDisplayLink?
    static func setHandler(_ link: CVDisplayLink, _ tick: @escaping @Sendable () -> Void)
    static func setDisplay(_ link: CVDisplayLink, _ display: CGDirectDisplayID)
    static func start(_ link: CVDisplayLink)
    static func stop(_ link: CVDisplayLink)
}

nonisolated private enum MarkdownDisplayLinkLegacy: MarkdownDisplayLinkCalls {
    @available(macOS, deprecated: 15.0)
    static func make() -> CVDisplayLink? {
        var link: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&link)
        return link
    }

    @available(macOS, deprecated: 15.0)
    static func setHandler(_ link: CVDisplayLink, _ tick: @escaping @Sendable () -> Void) {
        CVDisplayLinkSetOutputHandler(link) { _, _, _, _, _ in
            tick()
            return kCVReturnSuccess
        }
    }

    @available(macOS, deprecated: 15.0)
    static func setDisplay(_ link: CVDisplayLink, _ display: CGDirectDisplayID) {
        CVDisplayLinkSetCurrentCGDisplay(link, display)
    }

    @available(macOS, deprecated: 15.0)
    static func start(_ link: CVDisplayLink) { CVDisplayLinkStart(link) }

    @available(macOS, deprecated: 15.0)
    static func stop(_ link: CVDisplayLink) { CVDisplayLinkStop(link) }
}
#else
nonisolated private final class MarkdownDisplayClock: NSObject, @unchecked Sendable {
    nonisolated(unsafe) var onTick: (() -> Void)?
    private let queue: DispatchQueue
    nonisolated(unsafe) private var link: CADisplayLink?
    /// 上一拍交给队列的还没画完：这一拍不再交（画得慢时不排一串）。
    private let lock = NSLock()
    nonisolated(unsafe) private var ticking = false

    init?(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    func start() {
        onMain { [self] in
            if link == nil {
                let link = CADisplayLink(target: self, selector: #selector(step))
                // ProMotion 的屏上跟到 120 Hz（同终端的滚动）。
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                self.link = link
            }
            link?.isPaused = false
        }
    }

    func stop() {
        onMain { [self] in link?.isPaused = true }
    }

    /// 链接只在主线程上动。已经在主线程上（滚动、换文档时要帧）就当场做：派到主队列要等这一轮主线程忙完，
    /// 停下的链接晚一拍才转，滚动开头那几帧画不出来（探针量到过往回翻时画面停三步再一下跳两百点）。
    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    @objc private func step() {
        lock.lock()
        let busy = ticking
        ticking = true
        lock.unlock()
        guard !busy else { return }
        queue.async { [self] in
            onTick?()
            lock.lock()
            ticking = false
            lock.unlock()
        }
    }

    /// 不再用了（画帧循环停下）：`CADisplayLink` 强持着它的 target，不拆掉就放不掉。
    func invalidate() {
        onMain { [self] in
            link?.invalidate()
            link = nil
        }
    }
}
#endif

/// 画布的层。测试要读回画出来的像素时打开 `keepsLastDrawable`（再把 `framebufferOnly` 关掉），记下核心最后取的那个画面。
nonisolated final class MarkdownDocumentMetalLayer: CAMetalLayer {
    /// 之后新建的画布一开始就可读回（测试经 SwiftUI 挂视图、拿不到建好之前的层时用）。
    nonisolated(unsafe) static var readableForTests = false
    nonisolated(unsafe) var keepsLastDrawable = false
    nonisolated(unsafe) private(set) var lastDrawable: (any CAMetalDrawable)?
    /// 测试用：每个画面画的位置和上屏的时刻。
    nonisolated(unsafe) var frameLog: MarkdownDocumentFrameLog?

    override func nextDrawable() -> (any CAMetalDrawable)? {
        let drawable = super.nextDrawable()
        if keepsLastDrawable, let drawable { lastDrawable = drawable }
        if let frameLog, let drawable { frameLog.took(drawable) }
        return drawable
    }
}

/// 测试用：每个画面画的是哪个位置、什么时候上的屏（量滚动时一帧不落、画面和滚动在不在同一拍）。
/// 画面有时先取后画（链接先等空画面），有时画的时候才取（主线程上的一帧），两种顺序都配得上。
nonisolated final class MarkdownDocumentFrameLog: @unchecked Sendable {
    struct Frame { var y: Double?; var presented: CFTimeInterval = 0 }
    private let lock = NSLock()
    nonisolated(unsafe) private var frames: [Frame] = []
    nonisolated(unsafe) private var pendingY: Double?

    func drew(_ y: Double) {
        lock.lock()
        if let last = frames.indices.last, frames[last].y == nil { frames[last].y = y } else { pendingY = y }
        lock.unlock()
    }

    func took(_ drawable: any CAMetalDrawable) {
        lock.lock()
        let index = frames.count
        frames.append(Frame(y: pendingY))
        pendingY = nil
        lock.unlock()
        // 模拟器上没有上屏回调：那里不记上屏时刻（量帧节奏要真机）。
        #if !targetEnvironment(simulator)
        drawable.addPresentedHandler { [weak self] presented in
            guard let self else { return }
            lock.lock()
            frames[index].presented = presented.presentedTime
            lock.unlock()
        }
        #endif
    }

    /// 上了屏的画面，按上屏时刻排。
    var presented: [(y: Double, time: CFTimeInterval)] {
        lock.lock()
        defer { lock.unlock() }
        return frames.compactMap { frame in frame.y.flatMap { frame.presented > 0 ? ($0, frame.presented) : nil } }
            .sorted { $0.time < $1.time }
    }
}
