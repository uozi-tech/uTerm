import Darwin
import Foundation

/// 终端管家（`uterm-keeper`）和 `uTermShellAgent` 之间的话：一条连接一问一答，长度（4 字节大端）加 JSON；要交给终端的控制通道随第一个字节传过去。
///
/// 只加不改：App 更新后管家可能还是旧的（`KeeperRequest.version` 比它新时它先换成新的再接，见 `KeeperServer`），
/// 新旧两份 App 也可能同时开着。
nonisolated enum KeeperProtocol {
    static let version = 1
    static let socketName = "keeper.sock"
    static let lockName = "keeper.lock"
    static let maxMessageBytes = 4 * 1024 * 1024
}

nonisolated struct KeeperRequest: Codable, Equatable, Sendable {
    var version = KeeperProtocol.version
    /// 问的这一份 App 里的管家在哪。和正在跑的不是同一份时，管家换成它再接着干。
    var keeper: String
    /// 要起的终端；没有就只是问问它在不在。
    var spawn: Spawn?

    struct Spawn: Codable, Equatable, Sendable {
        /// `uterm-holder` 的参数，不含它自己的路径：起哪个 holder 由管家定，这里说了不算。
        var arguments: [String]
        var environment: [String]
        var logPath: String
        var ownsResponsibility: Bool
        /// 随请求带着控制通道，放到这个 fd 上。
        var controlFD: Int32?
    }
}

nonisolated struct KeeperReply: Codable, Equatable, Sendable {
    var version = KeeperProtocol.version
    /// 它起的、还在的终端有几个。
    var terminals: Int?
    var pid: Int32?
    /// 正在换成新的一份：这一条没有做，重新连再问一次。
    var isRenewing: Bool?
    var error: String?
}

nonisolated enum KeeperWire {
    struct Failure: LocalizedError {
        let what: String
        var errorDescription: String? { what }
    }

    static func send(_ value: some Encodable, over fd: Int32, passing passed: Int32? = nil) throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= KeeperProtocol.maxMessageBytes else { throw Failure(what: "message too long") }
        var length = UInt32(body.count).bigEndian
        let data = withUnsafeBytes(of: &length) { Data($0) } + body
        var sent = try sendFirst(data, over: fd, passing: passed)
        while sent < data.count {
            let count = data[(data.startIndex + sent)...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure(what: "send: " + String(cString: strerror(errno))) }
            sent += count
        }
    }

    /// 收到的 fd 归调用方关。
    static func receive<T: Decodable>(_ type: T.Type, over fd: Int32) throws -> (value: T, passed: Int32?) {
        var passed: Int32?
        do {
            var data = Data()
            while data.count < 4 { data += try read(fd, 4 - data.count, &passed) }
            let length = data.reduce(0) { $0 << 8 | Int($1) }
            guard length <= KeeperProtocol.maxMessageBytes else { throw Failure(what: "message too long") }
            var body = Data()
            while body.count < length { body += try read(fd, length - body.count, &passed) }
            return (try JSONDecoder().decode(type, from: body), passed)
        } catch {
            if let passed { close(passed) }
            throw error
        }
    }

    private static func sendFirst(_ data: Data, over fd: Int32, passing passed: Int32?) throws -> Int {
        guard let passed else { return 0 }
        var bytes = [UInt8](data), control = [UInt8](repeating: 0, count: space)
        let count = bytes.withUnsafeMutableBytes { body in
            control.withUnsafeMutableBytes { control in
                let header = control.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
                header.pointee = cmsghdr(cmsg_len: socklen_t(headerSize + MemoryLayout<Int32>.size), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS)
                control.storeBytes(of: passed, toByteOffset: headerSize, as: Int32.self)
                var piece = iovec(iov_base: body.baseAddress, iov_len: body.count)
                return withUnsafeMutablePointer(to: &piece) { piece in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: piece, msg_iovlen: 1,
                                         msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    return sendmsg(fd, &message, 0)
                }
            }
        }
        guard count > 0 else { throw Failure(what: "sendmsg: " + String(cString: strerror(errno))) }
        return count
    }

    private static func read(_ fd: Int32, _ wanted: Int, _ passed: inout Int32?) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: min(wanted, 64 * 1024)), control = [UInt8](repeating: 0, count: space)
        var received: Int32?
        let count = bytes.withUnsafeMutableBytes { body in
            control.withUnsafeMutableBytes { control -> Int in
                var piece = iovec(iov_base: body.baseAddress, iov_len: body.count)
                return withUnsafeMutablePointer(to: &piece) { piece in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: piece, msg_iovlen: 1,
                                         msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    let count = recvmsg(fd, &message, 0)
                    let header = control.baseAddress!.assumingMemoryBound(to: cmsghdr.self).pointee
                    if count > 0, message.msg_controllen >= headerSize + MemoryLayout<Int32>.size, header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS {
                        received = control.load(fromByteOffset: headerSize, as: Int32.self)
                    }
                    return count
                }
            }
        }
        if let received {
            _ = fcntl(received, F_SETFD, FD_CLOEXEC)
            if let old = passed { close(old) }
            passed = received
        }
        if count < 0, errno == EINTR { return Data() }
        guard count > 0 else { throw Failure(what: count == 0 ? "closed" : "recvmsg: " + String(cString: strerror(errno))) }
        return Data(bytes[..<count])
    }

    // `CMSG_LEN`、`CMSG_SPACE` 是宏，Swift 里没有；macOS 上按 4 字节对齐。
    private static let headerSize = MemoryLayout<cmsghdr>.size
    private static let space = headerSize + MemoryLayout<Int32>.size
}
