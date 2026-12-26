import Darwin
import Foundation

/// 主线程一口气忙过 `limit` 时隔几毫秒记一次它的调用栈，事后看时间花在哪（`report`）。探针用：`sample` 自己会把被量的拖慢好几倍，
/// 只偶尔出现的停顿也等不到它。
final class MainThreadWatch: @unchecked Sendable {
    private let main: thread_t
    private let limit: Double
    private let lock = NSLock()
    private var stacks: [[UInt]] = []
    private var lastBeat = 0.0
    private var isStopped = false

    /// 在主线程上建。
    init(limit: Double = 0.1) {
        main = mach_thread_self()
        self.limit = limit
        beat()
        let thread = Thread { [self] in watch() }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// 主线程每转一圈叫一次。
    func beat() { lock.withLock { lastBeat = CFAbsoluteTimeGetCurrent() } }
    func stop() { lock.withLock { isStopped = true } }

    private func watch() {
        while !lock.withLock({ isStopped }) {
            usleep(5000)
            guard CFAbsoluteTimeGetCurrent() - lock.withLock({ lastBeat }) > limit else { continue }
            let stack = capture()
            lock.withLock { stacks.append(stack) }
        }
        mach_port_deallocate(mach_task_self_, main)
    }

    /// 停住主线程的这一会儿不能分配内存、不能拿锁：它可能正拿着。
    private func capture() -> [UInt] {
        #if arch(arm64)
        var frames = [UInt](repeating: 0, count: 400)
        var count = 0
        frames.withUnsafeMutableBufferPointer { frames in
            var state = arm_thread_state64_t()
            var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
            guard thread_suspend(main) == KERN_SUCCESS else { return }
            let result = withUnsafeMutablePointer(to: &state) {
                $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(main, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &size) }
            }
            if result == KERN_SUCCESS {
                frames[0] = UInt(state.__pc)
                count = 1
                var pointer = UInt(state.__fp)
                while count < frames.count, pointer != 0, pointer & 0xF == 0 {
                    var pair: (UInt, UInt) = (0, 0)
                    var read: vm_size_t = 0
                    guard vm_read_overwrite(mach_task_self_, vm_address_t(pointer), 16,
                                            withUnsafeMutablePointer(to: &pair) { vm_address_t(UInt(bitPattern: $0)) }, &read) == KERN_SUCCESS else { break }
                    frames[count] = pair.1 & 0x0000_007F_FFFF_FFFF
                    count += 1
                    guard pair.0 > pointer else { break }
                    pointer = pair.0
                }
            }
            thread_resume(main)
        }
        return Array(frames[..<count])
        #else
        return []
        #endif
    }

    /// 出现得最多的函数（含它调用的），从多到少。
    func report(_ limit: Int) -> [(count: Int, name: String)] {
        var counts: [String: Int] = [:]
        for stack in lock.withLock({ stacks }) {
            for name in Set(stack.map(Self.name)) { counts[name, default: 0] += 1 }
        }
        return counts.sorted { $0.value > $1.value }.prefix(limit).map { ($0.value, $0.key) }
    }

    private static func name(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let symbol = info.dli_sname else { return "?" }
        return String(cString: symbol)
    }
}
