//
//  InMemoryTerminalSession.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import Foundation
import GhosttyKit

public struct InMemoryTerminalViewport: Sendable, Equatable {
    public var columns: UInt16
    public var rows: UInt16
    public var widthPixels: UInt32
    public var heightPixels: UInt32
    public var cellWidthPixels: UInt32
    public var cellHeightPixels: UInt32

    public init(
        columns: UInt16,
        rows: UInt16,
        widthPixels: UInt32 = 0,
        heightPixels: UInt32 = 0,
        cellWidthPixels: UInt32 = 0,
        cellHeightPixels: UInt32 = 0,
    ) {
        self.columns = columns
        self.rows = rows
        self.widthPixels = widthPixels
        self.heightPixels = heightPixels
        self.cellWidthPixels = cellWidthPixels
        self.cellHeightPixels = cellHeightPixels
    }
}

public enum TerminalSessionBackend: Sendable {
    case exec
    case inMemory(InMemoryTerminalSession)

    func isEquivalent(to other: TerminalSessionBackend) -> Bool {
        switch (self, other) {
        case (.exec, .exec):
            true
        case let (.inMemory(lhs), .inMemory(rhs)):
            lhs === rhs
        default:
            false
        }
    }
}

typealias InMemoryTerminalSurfaceAccess = InMemoryTerminalSession

public final class InMemoryTerminalSession: @unchecked Sendable {
    typealias Write = @Sendable (ghostty_surface_t, Data) -> Void
    typealias ProcessExit = @Sendable (ghostty_surface_t, UInt32, UInt64) -> Void
    typealias Tick = @Sendable (ghostty_surface_t) -> Void

    private struct BacklogObserver {
        let highWater: Int
        let lowWater: Int
        let handler: @Sendable (Bool) -> Void
    }

    private static let slowSurfaceWriteThreshold: TimeInterval = 0.5
    // Detached write cap (1 MiB); up to 2x held before trimming so floods trim amortised O(1).
    private static let pendingWriteByteLimit = 1 << 20
    // Parsing fills Ghostty's 64-slot app mailbox; main-thread waiters poll and tick between slices.
    private static let mainThreadPollInterval: TimeInterval = 0.01
    // Yield between batches so `waitForPendingOutput` barriers aren't starved by a live flood.
    private static let drainBatchLimit = 64

    private let resizeLock = NSLock()
    private var lastResize: InMemoryTerminalViewport?
    /// uTerm 本地补丁：新挂上一个 surface 之后，它的终端报来的第一次尺寸不去重（见 `setSurface`）。
    private var forcesNextResize = false
    /// uTerm 本地补丁：resize 回调（IO 线程）读格子像素用的 surface。和 `surface` 那份分开、单独一把只做赋值的锁：
    /// IO 线程报 resize 时拿着引擎的终端锁，要是去等 `condition`（主线程可能拿着它等一次正在解析、等着同一把
    /// 终端锁的写入），就死锁了。surface 拆掉之前先在这里清空（`clearSurface`），读的时候拿着锁，读到的 surface 不会被放掉。
    private let cellSourceLock = NSLock()
    private var cellSource: ghostty_surface_t?
    private let writeHandler: @Sendable (Data) -> Void
    private let resizeHandler: @Sendable (InMemoryTerminalViewport) -> Void

    private let condition = NSCondition()
    private let outputQueue = DispatchQueue(
        label: "com.lakr233.libghostty-spm.in-memory-output",
        qos: .userInitiated,
    )
    private let surfaceWrite: Write
    private let surfaceReplay: Write
    private let processExit: ProcessExit
    private let tick: Tick

    private var surface: ghostty_surface_t?
    private var activeOperations = 0
    private var operations = InMemoryTerminalPendingOperations()
    private var pendingTrimOwed = false
    private var isDrainScheduled = false
    private var backlogObserver: BacklogObserver?
    private var isBacklogged = false

    /// Skip resize dispatches when only pixel metrics changed and the grid did not.
    /// Off by default so hosts reading pixel dimensions still see sub-cell updates.
    public let suppressesPixelOnlyResizes: Bool

    public convenience init(
        write: @escaping @Sendable (Data) -> Void,
        resize: @escaping @Sendable (InMemoryTerminalViewport) -> Void,
        suppressesPixelOnlyResizes: Bool = false,
    ) {
        self.init(
            write: write,
            resize: resize,
            suppressesPixelOnlyResizes: suppressesPixelOnlyResizes,
            surfaceWrite: Self.writeToSurface,
            surfaceReplay: Self.replayToSurface,
            processExit: { ghostty_surface_process_exit($0, $1, $2) },
            tick: { ghostty_app_tick(ghostty_surface_app($0)) },
        )
    }

    /// Test seam injecting surface C calls; replays default to `surfaceWrite` and tick to a no-op.
    init(
        write: @escaping @Sendable (Data) -> Void,
        resize: @escaping @Sendable (InMemoryTerminalViewport) -> Void,
        suppressesPixelOnlyResizes: Bool = false,
        surfaceWrite: @escaping Write,
        surfaceReplay: Write? = nil,
        processExit: @escaping ProcessExit = { ghostty_surface_process_exit($0, $1, $2) },
        tick: @escaping Tick = { _ in },
    ) {
        writeHandler = write
        resizeHandler = resize
        self.suppressesPixelOnlyResizes = suppressesPixelOnlyResizes
        self.surfaceWrite = surfaceWrite
        self.surfaceReplay = surfaceReplay ?? surfaceWrite
        self.processExit = processExit
        self.tick = tick
    }

    // MARK: - Surface Lifecycle

    func setSurface(_ surface: ghostty_surface_t?) {
        // uTerm 本地补丁：新 surface 的终端出生时是默认网格，要等 IO 线程处理完第一条 resize 才到真实尺寸，
        // 而 resize 回调正好在那之前发出。宿主靠这次回调知道「可以往新 surface 里灌回放了」；网格和上一个 surface
        // 一样时回调会被下面的去重吞掉，所以对新 surface 的第一次回调放行。
        if surface != nil {
            resizeLock.withLock { forcesNextResize = true }
        }
        cellSourceLock.withLock { cellSource = surface }
        withLockNotifyingBacklog {
            let previous = self.surface
            self.surface = nil
            waitForActiveOperations(ticking: previous)
            self.surface = surface
            if surface != nil {
                if pendingTrimOwed {
                    pendingTrimOwed = false
                    operations.trimWrites(toLimit: Self.pendingWriteByteLimit)
                }
                scheduleDrain()
            }
        }
        TerminalDebugLog.log(.lifecycle, "in-memory session surface=\(surface == nil ? "nil" : "set")")
    }

    func clearSurface(ifMatches expectedSurface: ghostty_surface_t?) {
        cellSourceLock.withLock {
            if cellSource == expectedSurface { cellSource = nil }
        }
        condition.lock()
        guard surface == expectedSurface else {
            let hasCurrent = surface != nil
            condition.unlock()
            TerminalDebugLog.log(
                .lifecycle,
                "in-memory session clear skipped expected=\(expectedSurface == nil ? "nil" : "set") current=\(hasCurrent ? "set" : "nil")",
            )
            return
        }
        surface = nil
        waitForActiveOperations(ticking: expectedSurface)
        condition.unlock()
        TerminalDebugLog.log(.lifecycle, "in-memory session surface=nil matched")
    }

    var currentSurface: ghostty_surface_t? {
        condition.withLock { surface }
    }

    // MARK: - Viewport Read

    /// Returns the active viewport as `\n`-joined rows, or `nil` if no surface is attached.
    /// Reads one exact row at a time so soft-wrapped lines stay aligned with viewport row indices.
    public func readViewportText() -> String? {
        withCurrentSurface { surface -> String? in
            let size = ghostty_surface_size(surface)
            guard size.columns > 0 else { return "" }
            var lines: [String] = []
            lines.reserveCapacity(Int(size.rows))
            for row in 0 ..< UInt32(size.rows) {
                let selection = ghostty_selection_s(
                    top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: row),
                    bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: UInt32(size.columns) - 1, y: row),
                    rectangle: false,
                )
                var out = ghostty_text_s()
                guard ghostty_surface_read_text(surface, selection, &out) else {
                    return nil
                }
                defer { ghostty_surface_free_text(surface, &out) }
                guard let textPtr = out.text, out.text_len > 0 else {
                    lines.append("")
                    continue
                }
                let raw = UnsafeRawBufferPointer(start: textPtr, count: Int(out.text_len))
                lines.append(String(decoding: raw, as: UTF8.self))
            }
            return lines.joined(separator: "\n")
        } ?? nil
    }

    /// uTerm 本地补丁：surface 的终端最近一次报来的网格（resize 回调里的那个值，IO 线程在改终端网格之前报）。
    /// 和 `surfaceGrid` 不同：`surfaceGrid` 是主线程刚设下的尺寸，IO 线程上的终端可能还没改过去；这个是终端
    /// 已经（或马上就要）用的网格——此后排进去的字节和回放都按它解析。还没报过时 nil。
    public var reportedGrid: InMemoryTerminalViewport? {
        resizeLock.lock()
        defer { resizeLock.unlock() }
        return lastResize
    }

    /// uTerm 本地补丁：surface 的终端此刻的网格（行列数与格子像素）；没挂 surface 时 nil。
    /// 宿主在 surface 刚建好时读它：往里回放一段重建出来的历史之前，要先知道接收端现在是多大
    /// （resize 回调只在尺寸变化时才来，重新挂上同样大小的 surface 不会再报）。
    public var surfaceGrid: InMemoryTerminalViewport? {
        withCurrentSurface { surface -> InMemoryTerminalViewport? in
            let size = ghostty_surface_size(surface)
            guard size.columns > 0, size.rows > 0 else { return nil }
            return InMemoryTerminalViewport(
                columns: size.columns,
                rows: size.rows,
                widthPixels: size.width_px,
                heightPixels: size.height_px,
                cellWidthPixels: size.cell_width_px,
                cellHeightPixels: size.cell_height_px,
            )
        } ?? nil
    }

    func updateViewport(_ size: TerminalGridMetrics) {
        TerminalDebugLog.log(.metrics, "in-memory viewport update \(size.debugSummary)")
        dispatchResize(InMemoryTerminalViewport(
            columns: size.columns,
            rows: size.rows,
            widthPixels: size.widthPixels,
            heightPixels: size.heightPixels,
            cellWidthPixels: size.cellWidthPixels,
            cellHeightPixels: size.cellHeightPixels,
        ))
    }

    // MARK: - Receiving Data

    /// Enqueue live host output for in-order parsing on the session's serial queue.
    /// Output arriving while detached is buffered (oldest dropped past 1 MiB) and flushed on attach.
    public func receive(_ data: Data) {
        withLockNotifyingBacklog {
            if surface == nil {
                operations.appendCoalescing(data)
                if operations.writeByteCount > Self.pendingWriteByteLimit {
                    pendingTrimOwed = true
                    if operations.writeByteCount > 2 * Self.pendingWriteByteLimit {
                        operations.trimWrites(toLimit: Self.pendingWriteByteLimit)
                    }
                }
            } else {
                operations.append(.write(data))
                scheduleDrain()
            }
        }
        TerminalDebugLog.log(.output, "terminal <- host \(TerminalDebugLog.describe(data))")
    }

    /// Enqueue reconstructed history in order with live output, suppressing terminal query replies.
    /// Sent as one write (`ghostty_surface_write_buffer_replay`) and exempt from the 1 MiB detached cap.
    public func receiveReplay(_ data: Data) {
        guard !data.isEmpty else { return }
        withLockNotifyingBacklog {
            operations.append(.replay(data))
            if surface != nil {
                scheduleDrain()
            }
        }
        TerminalDebugLog.log(.output, "terminal <- host replay bytes=\(data.count)")
    }

    /// Drops queued live and replayed bytes not yet started by the parser and returns how many.
    /// In-flight writes finish and queued process exits stay ordered.
    @discardableResult
    public func discardPendingOutput() -> Int {
        let dropped = withLockNotifyingBacklog {
            let count = operations.removeAllOutput()
            pendingTrimOwed = false
            return count
        }
        TerminalDebugLog.log(.output, "pending output discarded bytes=\(dropped)")
        return dropped
    }

    /// uTerm 本地补丁：和 ``discardPendingOutput()`` 一样丢掉还没交给 surface 解析的输出，但把其中的实时字节按先后
    /// 拼好交回来（`dropped` 是一共丢了多少字节）。宿主暂停喂 surface 时拿着它们，恢复时连同暂停期间的输出一起用 ``receiveReplay(_:)`` 补进去——
    /// surface 只是晚一点解析同一串字节，视口和选区照常留着，不必整屏回放。`complete` 为 false 时交回的不是全部
    /// （丢掉的里面夹着回放，或者队列里留着进程退出），宿主只能整屏回放。正在解析的那一块不受影响。
    public func takePendingWrites() -> (data: Data, complete: Bool, dropped: Int) {
        let taken = withLockNotifyingBacklog {
            pendingTrimOwed = false
            return operations.removeAllWrites()
        }
        TerminalDebugLog.log(.output, "pending writes taken bytes=\(taken.dropped) complete=\(taken.complete)")
        return taken
    }

    /// uTerm 本地补丁：在这之前交来的输出（``receive(_:)``、``receiveReplay(_:)``）都被 surface 解析完之后调 `body`，
    /// 在会话的输出队列上（不是主线程）。没挂 surface 时等下一个 surface 解析完再调。
    public func afterPendingOutput(_ body: @escaping @Sendable () -> Void) {
        condition.withLock {
            operations.append(.marker(body))
            if surface != nil {
                scheduleDrain()
            }
        }
    }

    /// Bytes passed to ``receive(_:)`` or ``receiveReplay(_:)`` not yet handed to a surface.
    public var pendingOutputByteCount: Int {
        condition.withLock { operations.writeByteCount + operations.replayByteCount }
    }

    /// Invokes `handler(true)` at `highWater` and `handler(false)` at `lowWater` or below.
    /// Runs outside the session lock on the thread crossing the threshold; `nil` clears it.
    public func setOutputBacklogHandler(
        highWater: Int,
        lowWater: Int,
        _ handler: (@Sendable (_ isBacklogged: Bool) -> Void)?,
    ) {
        precondition(lowWater < highWater, "lowWater must be below highWater")
        let observer = handler.map { BacklogObserver(highWater: highWater, lowWater: lowWater, handler: $0) }
        withLockNotifyingBacklog {
            backlogObserver = observer
            isBacklogged = false
        }
    }

    /// Feed a UTF-8 string into the terminal from the host backend.
    public func receive(_ string: String) {
        guard let data = string.data(using: .utf8) else { return }
        receive(data)
    }

    /// Inject input bytes directly into the host-side consumer, bypassing key translation.
    public func sendInput(_ data: Data) {
        TerminalDebugLog.log(.input, "host <- direct input \(TerminalDebugLog.describe(data))")
        writeHandler(data)
    }

    // MARK: - Process Exit

    /// Enqueue a host-managed process exit after all previously received data.
    public func finish(exitCode: UInt32, runtimeMilliseconds: UInt64) {
        condition.withLock {
            operations.append(.processExit(exitCode: exitCode, runtimeMilliseconds: runtimeMilliseconds))
            if surface != nil {
                scheduleDrain()
            }
        }
        TerminalDebugLog.log(.lifecycle, "process exit exitCode=\(exitCode) runtimeMs=\(runtimeMilliseconds)")
    }

    // MARK: - C Callbacks

    static let receiveBufferCallback: ghostty_surface_receive_buffer_cb = { userdata, ptr, len in
        guard let userdata else { return }
        let session = Unmanaged<InMemoryTerminalSession>.fromOpaque(userdata).takeUnretainedValue()
        let data = Data(bytes: ptr, count: len)
        TerminalDebugLog.log(.input, "host <- terminal \(TerminalDebugLog.describe(data))")
        session.writeHandler(data)
    }

    static let receiveResizeCallback: ghostty_surface_receive_resize_cb = { userdata, cols, rows, widthPx, heightPx in
        guard let userdata else { return }
        let session = Unmanaged<InMemoryTerminalSession>.fromOpaque(userdata).takeUnretainedValue()
        TerminalDebugLog.log(.metrics, "receive resize cols=\(cols) rows=\(rows) pixels=\(widthPx)x\(heightPx)")
        let cell = session.currentCellPixels()
        session.dispatchResize(InMemoryTerminalViewport(
            columns: cols,
            rows: rows,
            widthPixels: widthPx,
            heightPixels: heightPx,
            cellWidthPixels: cell?.width ?? 0,
            cellHeightPixels: cell?.height ?? 0,
        ))
    }

    /// uTerm 本地补丁：surface 此刻的格子像素，给 resize 回调带上（引擎的回调只给行列数和终端区的像素尺寸，
    /// 没留白时终端区像素 = 视图像素，推不出格子）。宿主的影子终端要在这个回调里同时跟上行列数和格子像素
    /// （尺寸查询、图片协议按格子像素算），宿主按行填满时只改格子高、不改行列数，没有这个就收不到那次变化。
    ///
    /// 在 IO 线程上读主线程维护的 surface 尺寸（同 `readViewportText` 在任意线程读 `ghostty_surface_size`）：读到的
    /// 不会比这次回调旧——主线程每次改尺寸 / 格子都会再排一条 resize，引擎处理到最后那条时读到的就是最终值。
    /// 没挂 surface 时 nil（合并时沿用上一次的）。
    private func currentCellPixels() -> (width: UInt32, height: UInt32)? {
        cellSourceLock.lock()
        defer { cellSourceLock.unlock() }
        guard let cellSource else { return nil }
        let size = ghostty_surface_size(cellSource)
        guard size.cell_width_px > 0, size.cell_height_px > 0 else { return nil }
        return (size.cell_width_px, size.cell_height_px)
    }

    private func dispatchResize(_ resize: InMemoryTerminalViewport) {
        let (merged, shouldDispatch, logLabel): (InMemoryTerminalViewport, Bool, String) = resizeLock.withLock {
            let merged = mergedResize(resize)
            let forced = forcesNextResize
            forcesNextResize = false
            guard forced || merged != lastResize else {
                return (merged, false, "unchanged")
            }
            let gridChanged = lastResize.map {
                $0.columns != merged.columns || $0.rows != merged.rows
            } ?? true
            // uTerm 本地补丁：格子像素变了也要报（宿主按行填满时只调格子高、行列数不变）。拖分隔条那种「视图像素变了、
            // 格子没变」的照旧不报。
            let cellChanged = lastResize.map {
                $0.cellWidthPixels != merged.cellWidthPixels || $0.cellHeightPixels != merged.cellHeightPixels
            } ?? true
            lastResize = merged
            if suppressesPixelOnlyResizes, !gridChanged, !cellChanged, !forced {
                return (merged, false, "sub-cell skipped")
            }
            return (merged, true, "dispatched")
        }

        TerminalDebugLog.log(
            .metrics,
            "resize \(logLabel) cols=\(merged.columns) rows=\(merged.rows) pixels=\(merged.widthPixels)x\(merged.heightPixels) cell=\(merged.cellWidthPixels)x\(merged.cellHeightPixels)",
        )
        guard shouldDispatch else { return }
        resizeHandler(merged)
    }

    private func mergedResize(_ resize: InMemoryTerminalViewport) -> InMemoryTerminalViewport {
        guard let lastResize else { return resize }
        return InMemoryTerminalViewport(
            columns: resize.columns,
            rows: resize.rows,
            widthPixels: resize.widthPixels == 0 ? lastResize.widthPixels : resize.widthPixels,
            heightPixels: resize.heightPixels == 0 ? lastResize.heightPixels : resize.heightPixels,
            cellWidthPixels: resize.cellWidthPixels == 0 ? lastResize.cellWidthPixels : resize.cellWidthPixels,
            cellHeightPixels: resize.cellHeightPixels == 0 ? lastResize.cellHeightPixels : resize.cellHeightPixels,
        )
    }

    /// Blocks until every previously enqueued write has been parsed, ticking on the main thread
    /// to avoid mailbox deadlock. Returns `false` if detached output is still waiting for a surface.
    @discardableResult
    public func waitForPendingOutput() -> Bool {
        let target = condition.withLock { operations.appendedSequence }
        while true {
            waitForOutputQueueBarrier()
            let (attached, done, empty) = condition.withLock {
                (surface != nil, operations.retiredSequence >= target, operations.isEmpty)
            }
            if !attached { return empty }
            if done { return true }
        }
    }

    // MARK: - Output Queue & Surface Synchronization

    private func withLockNotifyingBacklog<T>(_ body: () -> T) -> T {
        condition.lock()
        let result = body()
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
        return result
    }

    private func withCurrentSurface<Result>(_ operation: (ghostty_surface_t) -> Result) -> Result? {
        let activeSurface: ghostty_surface_t? = condition.withLock {
            guard let surface else { return nil }
            activeOperations += 1
            return surface
        }
        guard let activeSurface else { return nil }
        defer { finishOperation() }
        return operation(activeSurface)
    }

    private func waitForOutputQueueBarrier() {
        if Thread.isMainThread {
            let drained = DispatchSemaphore(value: 0)
            outputQueue.async { drained.signal() }
            while drained.wait(timeout: .now() + Self.mainThreadPollInterval) == .timedOut {
                tickCurrentSurface()
            }
        } else {
            outputQueue.sync {}
        }
    }

    // Ticks outside the lock without bumping activeOperations: a close callback may re-enter `clearSurface`.
    private func tickCurrentSurface() {
        if let current = condition.withLock({ surface }) {
            tick(current)
        }
    }

    // Called with `condition` held.
    private func scheduleDrain() {
        guard !isDrainScheduled else { return }
        isDrainScheduled = true
        outputQueue.async { [self] in drain() }
    }

    private func drain() {
        for _ in 0 ..< Self.drainBatchLimit {
            guard drainOne() else { return }
        }
        condition.withLock {
            isDrainScheduled = false
            if surface != nil, !operations.isEmpty {
                scheduleDrain()
            }
        }
    }

    private func drainOne() -> Bool {
        let next: (ghostty_surface_t, InMemoryTerminalPendingOperations.Operation)? = condition.withLock {
            guard let surface, let operation = operations.popFirst() else {
                isDrainScheduled = false
                return nil
            }
            activeOperations += 1
            return (surface, operation)
        }
        guard let (surface, operation) = next else { return false }

        defer { finishOperation() }
        switch operation {
        case let .write(data):
            surfaceWrite(surface, data)
        case let .replay(data):
            surfaceReplay(surface, data)
        case let .processExit(exitCode, runtimeMilliseconds):
            processExit(surface, exitCode, runtimeMilliseconds)
        case let .marker(body):
            body()
        }
        return true
    }

    // Called with `condition` held; caller invokes the returned closure after unlocking.
    private func takeBacklogChange() -> (() -> Void)? {
        guard let backlogObserver else { return nil }
        let bytes = operations.writeByteCount + operations.replayByteCount
        let backlogged = isBacklogged ? bytes > backlogObserver.lowWater : bytes >= backlogObserver.highWater
        guard backlogged != isBacklogged else { return nil }
        isBacklogged = backlogged
        let handler = backlogObserver.handler
        return { handler(backlogged) }
    }

    private func finishOperation() {
        withLockNotifyingBacklog {
            activeOperations -= 1
            if activeOperations == 0 {
                condition.broadcast()
            }
        }
    }

    // Called with `condition` held. `previous` stays alive until in-flight C calls finish.
    private func waitForActiveOperations(ticking previous: ghostty_surface_t?) {
        while activeOperations > 0 {
            guard Thread.isMainThread, let previous else {
                condition.wait()
                continue
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: Self.mainThreadPollInterval))
            guard activeOperations > 0 else { return }
            condition.unlock()
            tick(previous)
            condition.lock()
        }
    }

    private static func writeToSurface(_ surface: ghostty_surface_t, _ data: Data) {
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let duration = ProcessInfo.processInfo.systemUptime - start
            if duration >= slowSurfaceWriteThreshold {
                TerminalDebugLog.log(
                    .output,
                    "surface write slow bytes=\(data.count) duration=\(String(format: "%.3f", duration))s",
                )
            }
        }
        data.withUnsafeBytes { buffer in
            guard let ptr = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            ghostty_surface_write_buffer(surface, ptr, UInt(buffer.count))
        }
    }

    private static func replayToSurface(_ surface: ghostty_surface_t, _ data: Data) {
        data.withUnsafeBytes { buffer in
            guard let ptr = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            ghostty_surface_write_buffer_replay(surface, ptr, UInt(buffer.count))
        }
    }
}
