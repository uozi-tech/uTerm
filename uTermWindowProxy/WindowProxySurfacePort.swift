import Darwin
import Foundation
import IOSurface

/// 把一块 `IOSurface` 交给独立窗口的代理进程。
///
/// 雷电 RDMA 收到的画面直接给代理显示，中间不拷贝，所以代理要拿到收画面的那块表面本身。表面不设 `IOSurfaceIsGlobal`
///（设了本机任何进程都能按编号读到远端的屏幕），只能经 mach port 交，而 socketpair 传不了 mach port。做法：
/// - 辅助程序起代理时，用「继承端口」给它一个发送权（`inheritedPort`）；
/// - 代理启动后把自己的收件端口交回去（`WindowProxySurfaceInbox.start`）；
/// - 主程序第一次用到某块表面时请辅助程序投一次，之后每帧照旧只在 socketpair 上发表面编号。
nonisolated enum WindowProxySurfacePort {
    private static let messageID: mach_msg_id_t = 0x7554_5346
    /// 消息头 24 字节、描述符个数 4 字节、一个端口描述符 12 字节。
    private static let messageBytes = 40

    /// 新建一个端口，收、发两种权利都在本进程手里。
    static func makePort(queueLimit: UInt32 = 32) -> mach_port_t? {
        var port = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS else { return nil }
        guard mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            destroyPort(port)
            return nil
        }
        var limits = mach_port_limits(mpl_qlimit: queueLimit)
        _ = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0, 1)
            }
        }
        return port
    }

    /// 放掉 `makePort` 建的端口（收、发两种权利）。
    static func destroyPort(_ port: mach_port_t) {
        mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
        mach_port_deallocate(mach_task_self_, port)
    }

    /// 起子进程前设好它继承的发送权。`posix_spawnattr_set_registered_ports_np` 没有公开头文件，找不到就返回 false。
    static func setInheritedPort(_ port: mach_port_t, on attributes: inout posix_spawnattr_t?) -> Bool {
        typealias SetPorts = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, UnsafePointer<mach_port_t>, UInt32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "posix_spawnattr_set_registered_ports_np") else { return false }
        var ports = [port]
        return unsafeBitCast(symbol, to: SetPorts.self)(&attributes, &ports, 1) == 0
    }

    /// 起本进程的人留下的发送权。
    static func inheritedPort() -> mach_port_t? {
        var ports: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &ports, &count) == KERN_SUCCESS, let ports else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ports),
                          vm_size_t(Int(count) * MemoryLayout<mach_port_t>.stride))
        }
        return (0..<Int(count)).map { ports[$0] }.first { $0 != mach_port_t(MACH_PORT_NULL) }
    }

    /// 把 `right` 的一个发送权投到 `destination`，本进程手里的不动。
    static func send(_ right: mach_port_t, to destination: mach_port_t, timeoutMillis: UInt32) -> Bool {
        var words = [UInt32](repeating: 0, count: messageBytes / 4)
        words[0] = 0x8000_0000 | UInt32(MACH_MSG_TYPE_COPY_SEND) // MACH_MSGH_BITS_COMPLEX
        words[1] = UInt32(messageBytes)
        words[2] = destination
        words[5] = UInt32(bitPattern: messageID)
        words[6] = 1
        words[7] = right
        words[9] = UInt32(MACH_MSG_TYPE_COPY_SEND) << 16 // 类型是 MACH_MSG_PORT_DESCRIPTOR（0）
        return words.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
            let result = mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(messageBytes), 0,
                                  mach_port_name_t(MACH_PORT_NULL), timeoutMillis, mach_port_name_t(MACH_PORT_NULL))
            // 没投出去时权利可能已经收进消息里了，由 `mach_msg_destroy` 放掉。
            if result == MACH_SEND_TIMED_OUT || result == MACH_SEND_INTERRUPTED { mach_msg_destroy(header) }
            return result == MACH_MSG_SUCCESS
        }
    }

    /// 收一个发送权；`timeoutMillis` 内没有就返回 nil。拿到的人负责 `mach_port_deallocate`。
    static func receive(on port: mach_port_t, timeoutMillis: UInt32) -> mach_port_t? {
        var words = [UInt32](repeating: 0, count: 64)
        return words.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
            let result = mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, mach_msg_size_t(raw.count), port, timeoutMillis,
                                  mach_port_name_t(MACH_PORT_NULL))
            guard result == MACH_MSG_SUCCESS else { return nil }
            guard header.pointee.msgh_id == messageID, header.pointee.msgh_size == messageBytes,
                  header.pointee.msgh_bits & 0x8000_0000 != 0 else {
                mach_msg_destroy(header)
                return nil
            }
            return raw.load(fromByteOffset: 28, as: UInt32.self)
        }
    }

    static func send(_ surface: IOSurfaceRef, to destination: mach_port_t, timeoutMillis: UInt32) -> Bool {
        let port = IOSurfaceCreateMachPort(surface)
        guard port != mach_port_t(MACH_PORT_NULL) else { return false }
        defer { mach_port_deallocate(mach_task_self_, port) }
        return send(port, to: destination, timeoutMillis: timeoutMillis)
    }
}

/// 拿着它的时候这块表面算「在用」（计数在内核里，各进程通用）：雷电 RDMA 的接收端不会往上写下一帧。
nonisolated final class WindowProxySurfaceHold: @unchecked Sendable {
    let surface: IOSurfaceRef

    init(_ surface: IOSurfaceRef) {
        self.surface = surface
        IOSurfaceIncrementUseCount(surface)
    }

    deinit { IOSurfaceDecrementUseCount(surface) }
}

/// 代理进程的收件箱：收辅助程序投来的表面，按编号取。全进程一份，各窗口共用。
nonisolated final class WindowProxySurfaceInbox: @unchecked Sendable {
    static let shared = WindowProxySurfaceInbox()
    /// 这么久没用到的表面放掉（换过尺寸的旧表面，一块几十 MB）。要比主程序「投过就不再投」的时间长
    ///（`WindowProxySurfaceLedger.remember`），不然主程序以为代理有、代理已经放了。
    static let keep: TimeInterval = 10

    private let lock = NSLock()
    private var port: mach_port_t?
    private var surfaces: [IOSurfaceID: (surface: IOSurfaceRef, usedAt: TimeInterval)] = [:]

    /// 建收件端口，交给起本进程的人。
    func start(parent: mach_port_t? = WindowProxySurfacePort.inheritedPort()) -> Bool {
        guard let parent, let made = WindowProxySurfacePort.makePort() else { return false }
        guard WindowProxySurfacePort.send(made, to: parent, timeoutMillis: 1000) else {
            WindowProxySurfacePort.destroyPort(made)
            return false
        }
        lock.withLock { port = made }
        return true
    }

    /// 主程序先请人投、投成了才发编号，所以查不到时它已经在端口里排着，收下就有。
    func surface(id: IOSurfaceID) -> IOSurfaceRef? {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if surfaces[id] == nil, let port {
                surfaces = surfaces.filter { now - $0.value.usedAt < Self.keep }
                while surfaces[id] == nil, let right = WindowProxySurfacePort.receive(on: port, timeoutMillis: 100) {
                    if let surface = IOSurfaceLookupFromMachPort(right) { surfaces[IOSurfaceGetID(surface)] = (surface, now) }
                    mach_port_deallocate(mach_task_self_, right)
                }
            }
            surfaces[id]?.usedAt = now
            return surfaces[id]?.surface
        }
    }
}

/// 主程序这边的账：哪些表面已经投给了这个代理进程。
nonisolated final class WindowProxySurfaceLedger: @unchecked Sendable {
    static let remember: TimeInterval = 5
    private static let maxMisses = 3

    private let lock = NSLock()
    private let deliver: @Sendable (IOSurfaceRef) -> Bool
    private var deliveredAt: [IOSurfaceID: TimeInterval] = [:]
    private var misses = 0

    /// `deliver`：真的去投，等到有结果才返回。
    init(deliver: @escaping @Sendable (IOSurfaceRef) -> Bool) { self.deliver = deliver }

    /// 代理手里有这块表面了就返回 true。
    func share(_ surface: IOSurfaceRef) -> Bool {
        lock.withLock {
            guard misses < Self.maxMisses else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            let id = IOSurfaceGetID(surface)
            deliveredAt = deliveredAt.filter { now - $0.value < Self.remember }
            if deliveredAt[id] == nil, !deliver(surface) {
                misses += 1
                return false
            }
            deliveredAt[id] = now
            return true
        }
    }

    /// 代理说它没有：全部重新投。连着几次都这样就不再走这条路。
    func proxyMissedSurface() {
        lock.withLock {
            deliveredAt = [:]
            misses += 1
        }
    }

    func proxyShowedFrame() { lock.withLock { misses = 0 } }
}
