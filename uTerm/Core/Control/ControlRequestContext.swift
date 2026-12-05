import Darwin
import Foundation

/// 一条 IPC 请求在 socket 之外附带的东西：`SCM_RIGHTS` 交过来的 fd，和往这条连接回写
/// 进度的通道。`ControlServer` 建它、用 `@TaskLocal` 挂在 handler 的任务上；handler
/// （`sftp-get` / `sftp-put`）取 fd、报进度。
///
/// **fd 的归属**：`takeFileDescriptor()` 把它交给调用方，之后由调用方负责 `close`；
/// 没被取走的由 `closeUntaken()` 关 —— 服务端在 handler **真正返回之后**才调它，而不是
/// 在 `handler_timeout` 的时候，否则仍在跑的传输会写进一个已关闭、号码随时被复用的 fd。
///
/// **进度是可合并的**：handler 每落一段就 `recordSegment`，服务端的监督定时器每拍取走
/// 一次（`drainProgress`），把这段时间攒下的已完成段拼成一行发出去。客户端慢、socket
/// 缓冲满的时候就少发几行，已完成段不会丢 —— 它们留在这里等下一行。
nonisolated final class ControlRequestContext: @unchecked Sendable {
    @TaskLocal static var current: ControlRequestContext?

    private let lock = NSLock()
    private var fds: [Int32]
    private var bytes: Int64 = 0
    private var totalBytes: Int64?
    private var done: [ControlByteRange] = []
    private var dirty = false
    private var notices: [String] = []
    /// 发请求的那个进程（`utermctl`）的 pid：accept 后用 `LOCAL_PEERPID` 取到的。取不到为 nil。
    let peerPID: Int32?

    init(fileDescriptors: [Int32], peerPID: Int32? = nil) {
        self.fds = fileDescriptors
        self.peerPID = peerPID
    }

    /// 处理途中给客户端的一句提示（`ControlNotice`，如「在等用户允许」）。下一拍随进度行写出去。
    func postNotice(_ notice: String) {
        lock.withLock {
            guard !notices.contains(notice) else { return }
            notices.append(notice)
        }
    }

    /// 取走随请求交来的第一个 fd（所有权随之转移）。没有就是 nil。
    func takeFileDescriptor() -> Int32? {
        lock.withLock { fds.isEmpty ? nil : fds.removeFirst() }
    }

    /// 关掉没人取走的 fd。可重复调用。
    func closeUntaken() {
        let leftovers = lock.withLock { () -> [Int32] in
            defer { fds.removeAll() }
            return fds
        }
        for fd in leftovers { Darwin.close(fd) }
    }

    func setTotal(_ size: Int64) {
        lock.withLock {
            totalBytes = size
            dirty = true
        }
    }

    /// 一段落盘 / 写到远端了。
    func recordSegment(_ range: ControlByteRange) {
        lock.withLock {
            bytes += range.length
            done.append(range)
            dirty = true
        }
        IOActivity.touch()
    }

    /// 取走自上次以来的进度，编成一行（带结尾 `\n`）。没有新东西返回 nil。
    func drainProgress() -> Data? {
        let notice: String? = lock.withLock { notices.isEmpty ? nil : notices.removeFirst() }
        if let notice, var data = try? JSONEncoder().encode(ControlNoticeEvent(notice: notice)) {
            data.append(UInt8(ascii: "\n"))
            return data
        }
        let event: ControlProgressEvent? = lock.withLock {
            guard dirty else { return nil }
            defer {
                done.removeAll()
                dirty = false
            }
            return ControlProgressEvent(bytes: bytes, totalBytes: totalBytes, done: done)
        }
        guard let event, var data = try? JSONEncoder().encode(event) else { return nil }
        data.append(UInt8(ascii: "\n"))
        return data
    }
}
