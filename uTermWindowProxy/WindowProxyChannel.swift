import Darwin
import Foundation

/// 主程序这一端的 socketpair（与一个 `uTermWindowProxy` 进程相连）的唯一拥有者。
///
/// fd 只在这里关，且只在两件事都发生之后才关：读循环已经退出、发送队列里排在 `shutdown()` 之前的写都已执行完。
/// 之前是主线程同步 `close`、排队的写随后才在发送队列上执行：写会落到这个 fd 号上——此时它可能已被别的线程新开的
/// socket / 文件 / XPC 拿走，帧头写进不相干的连接；阻塞中的读在 `EINTR` 后也会接着读那个号。
///
/// - 所有写在同一个串行队列上（帧不交错），`shutdown()` 之后排到的写直接丢弃；
/// - `shutdown()` 立刻 `shutdown(SHUT_RDWR)`：对端读到 EOF（代理进程随之退出），卡在 `write` / `read` 里的线程马上返回，
///   代理进程卡住不读时主程序也不会永远等；
/// - 对端先断开（代理进程退出、崩溃）时读循环自己收尾，等同调用了 `shutdown()`。
nonisolated final class WindowProxyChannel: @unchecked Sendable {
    private let handle: FileHandle
    private let fd: Int32
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var isShut = false
    private var readerRunning = false
    private var readerDone = false
    private var writerDone = false
    private var closed = false

    init(handle: FileHandle, label: String = "com.uozi.uTerm.WindowProxyChannel") {
        self.handle = handle
        self.fd = handle.fileDescriptor
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    /// 还能收发（没有 `shutdown()`、对端也没断开）。
    var isOpen: Bool { lock.withLock { !isShut } }

    /// 排队写一帧。`completion` 在发送队列上调用：`true` = 整帧写进了 socket，`false` = 通道已关或写失败、这帧没发出去。
    func send(kind: WindowProxyWire.Kind, windowID: UInt32 = 0, payload: Data = Data(),
              completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async { [self] in
            // 检查和写之间被 `shutdown()` 也没关系：fd 还没关（关要等这个块之后排的收尾块），写只会得到 EPIPE。
            let ok = lock.withLock({ !isShut })
                && WindowProxyWire.writeFrame(fd: fd, kind: kind, windowID: windowID, payload: payload)
            completion?(ok)
        }
    }

    /// 在后台线程上阻塞读帧，每帧交给 `onFrame`（在读线程上调用）；读到 EOF、出错或被 `shutdown()` 后调一次 `onEnd`。
    /// 只能调用一次。
    func startReading(onFrame: @escaping @Sendable (WindowProxyWire.Kind, UInt32, Data) -> Void,
                      onEnd: @escaping @Sendable () -> Void) {
        let canStart = lock.withLock { () -> Bool in
            guard !readerRunning, !readerDone, !isShut else { return false }
            readerRunning = true
            return true
        }
        guard canStart else {
            onEnd()
            return
        }
        let fd = self.fd
        Thread.detachNewThread { [self] in
            while let (kind, windowID, payload) = WindowProxyWire.readFrame(fd: fd) {
                onFrame(kind, windowID, payload)
            }
            shutdown()
            lock.withLock { readerDone = true }
            closeIfFinished()
            onEnd()
        }
    }

    /// 不再收发。可以重复调用，任何线程都行。
    func shutdown() {
        let first = lock.withLock { () -> Bool in
            guard !isShut else { return false }
            isShut = true
            // 从没起过读循环：没有读者要等。
            if !readerRunning { readerDone = true }
            return true
        }
        guard first else { return }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        // 排在所有已入队的写之后：它执行时不会再有写碰这个 fd。
        queue.async { [self] in
            lock.withLock { writerDone = true }
            closeIfFinished()
        }
    }

    private func closeIfFinished() {
        let shouldClose = lock.withLock { () -> Bool in
            guard readerDone, writerDone, !closed else { return false }
            closed = true
            return true
        }
        if shouldClose { try? handle.close() }
    }
}
