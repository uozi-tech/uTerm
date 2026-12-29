import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

/// 一条已经登录、能收触摸的通道。任意线程可调。
nonisolated protocol RemoteNativeTouchSink: AnyObject, Sendable {
    /// `display` 是触摸落在哪块显示器上。
    func send(_ frame: RemoteTouchFrame, display: UInt32)
    /// 按着的手指全部抬起（流停了、挂上了帘幕）。
    func releaseAll()
    func close()
}

nonisolated enum RemoteNativeTouchOpening: Sendable {
    case opened(any RemoteNativeTouchSink)
    case failed(RemoteNativeTouchResult.Outcome)
}

/// 登录本机的「屏幕共享」，只用它送触摸。不要画面，也不送键鼠。
///
/// - 登录用方式 30（DH + AES），报文是明文 RFB，只走本机回环，不出这台 Mac。
/// - 刚登录的几秒里系统会丢掉触摸，而且不报错；之后 Mac 自己的指针动过 2 秒内也会丢，所以主控端开着原生触摸时不发指针移动。
/// - 手指按着时按 60 Hz 重发当前位置，网络抖动时系统看到的仍是一次连续的按住。
nonisolated final class RemoteScreenSharingTouch: RemoteNativeTouchSink, @unchecked Sendable {
    static let port: NWEndpoint.Port = 5900
    static let warmUp: Duration = .seconds(3)
    /// 系统声明能收触摸的消息编号。
    private static let touchMessage: UInt8 = 0x26

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "remote.native-touch", qos: .userInteractive)
    private let onClosed: @Sendable () -> Void
    // 以下只在 `queue` 上读写。
    private var hand = RemoteTouchPlayback()
    private var display: UInt32 = 0
    private var timer: DispatchSourceTimer?
    private var closed = false

    private init(connection: NWConnection, onClosed: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.onClosed = onClosed
    }

    /// `password == nil`：只看屏幕共享开没开。
    static func open(user: String, password: String?, port: NWEndpoint.Port = port, warmUp: Duration = warmUp,
                     onClosed: @escaping @Sendable () -> Void) async -> RemoteNativeTouchOpening {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        options.connectionTimeout = 5
        let connection = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: nil, tcp: options))
        let touch = RemoteScreenSharingTouch(connection: connection, onClosed: onClosed)
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            connection.cancel()
        }
        defer { deadline.cancel() }
        do {
            guard await touch.connect() else { return .failed(.sharingOff) }
            guard let password else {
                connection.cancel()
                return .failed(.needsPassword)
            }
            try await touch.login(user: user, password: password)
        } catch {
            connection.cancel()
            return .failed(error as? LoginError == .rejected ? .rejected : error as? LoginError == .noTouch ? .unsupported : .failed)
        }
        touch.queue.async { touch.drain() }
        try? await Task.sleep(for: warmUp)
        return touch.queue.sync(execute: { touch.closed }) ? .failed(.failed) : .opened(touch)
    }

    // MARK: - 送触摸

    func send(_ frame: RemoteTouchFrame, display: UInt32) {
        queue.async { [self] in
            self.display = display
            hand.receive(frame, at: Self.now)
            step()
        }
    }

    func releaseAll() {
        queue.async { [self] in
            hand.releaseAll()
            step()
        }
    }

    func close() {
        queue.async { [self] in
            hand.releaseAll()
            step()
            finish()
        }
    }

    private static var now: TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private func step() {
        guard !closed else { return }
        while let contacts = hand.next(at: Self.now) {
            connection.send(content: Self.message(contacts, display: display), completion: .idempotent)
        }
        guard hand.isActive else {
            timer?.cancel()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + RemoteTouchPlayback.interval, repeating: RemoteTouchPlayback.interval)
        timer.setEventHandler { [weak self] in self?.step() }
        timer.resume()
        self.timer = timer
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        // 排着的抬起送完再关。
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection] _ in connection.cancel() })
        onClosed()
    }

    /// 触摸报文：小端，屏幕共享自己的其他消息都是大端。报告是 58 字节的触摸屏报告（ID 9，5 个手指位）。
    static func message(_ contacts: [RemoteTouchContact], display: UInt32) -> Data {
        var report = [UInt8](repeating: 0, count: 58)
        report[0] = 9
        report[1] = UInt8(contacts.count)
        report[2] = UInt8(RemoteTouchFrame.maxContacts)
        for (index, contact) in contacts.prefix(RemoteTouchFrame.maxContacts).enumerated() {
            let at = 3 + index * 5
            report[at] = contact.id | (contact.down ? 0xC0 : 0)
            report[at + 1] = UInt8(contact.x & 0xFF)
            report[at + 2] = UInt8(contact.x >> 8)
            report[at + 3] = UInt8(contact.y & 0xFF)
            report[at + 4] = UInt8(contact.y >> 8)
        }
        func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        var message = little(UInt16(touchMessage)) + little(UInt16(16 + report.count))
        message += little(UInt16(1))
        message += [UInt8](repeating: 0, count: 8)
        message += little(display)
        message += little(UInt16(report.count))
        return Data(message + report)
    }

    // MARK: - 登录

    private enum LoginError: Error { case rejected, noTouch, unexpected }

    /// 连不上就是没开屏幕共享。
    private func connect() async -> Bool {
        await withCheckedContinuation { continuation in
            nonisolated(unsafe) var pending: CheckedContinuation<Bool, Never>? = continuation
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    pending?.resume(returning: true)
                    pending = nil
                case .waiting, .failed:
                    // 本机端口没人听时系统报的是「等待」，它自己会一直重试。
                    connection.cancel()
                case .cancelled:
                    pending?.resume(returning: false)
                    pending = nil
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func login(user: String, password: String) async throws {
        let version = try await read(12)
        guard version.starts(with: Array("RFB 003.".utf8)) else { throw LoginError.unexpected }
        try await write(version)
        let count = try await read(1)[0]
        guard count > 0, try await read(Int(count)).contains(30) else { throw LoginError.unexpected }
        try await write([30])
        let header = try await read(4)
        let size = Int(header[2]) << 8 | Int(header[3])
        guard (64...1024).contains(size) else { throw LoginError.unexpected }
        let prime = try await read(size), peer = try await read(size)
        guard let reply = Self.credentials(user: user, password: password, generator: Array(header[0..<2]), prime: prime, peer: peer)
        else { throw LoginError.rejected }
        try await write(reply)
        guard try await read(4) == [0, 0, 0, 0] else { throw LoginError.rejected }
        // 和别的查看者一起看（0x01）、报上 Apple 自己的能力表（0x80）。
        try await write([0x81])
        _ = try await read(20)
        let length = try await read(4).reduce(0) { $0 << 8 | Int($1) }
        guard (22...4096).contains(length) else { throw LoginError.noTouch }
        let name = try await read(length)
        guard Self.takesTouches(name) else { throw LoginError.noTouch }
        // 要控制权（SetMode 1），否则触摸不往下传。
        try await write([0x0A, 0, 0, 1])
    }

    /// 桌面名字段里夹着 Mac 认得的消息编号表：第 6 字节起，每位一个编号，高位在前。
    static func takesTouches(_ name: [UInt8]) -> Bool {
        let index = 6 + Int(touchMessage / 8)
        return name.count > index && name[index] >> (7 - touchMessage % 8) & 1 == 1
    }

    /// 方式 30 的应答：名字和密码各占 64 字节（不足的填随机数），用 DH 协商的密钥加密，后面跟我们的公钥。太长放不下返回 nil。
    static func credentials(user: String, password: String, generator: [UInt8], prime: [UInt8], peer: [UInt8],
                            secret: [UInt8] = random(64), padding: [UInt8] = random(128)) -> [UInt8]? {
        let user = Array(user.utf8) + [0], password = Array(password.utf8) + [0]
        guard user.count <= 64, password.count <= 64,
              let modulus = RemoteModularPower(modulus: prime) else { return nil }
        var block = padding
        block.replaceSubrange(0..<user.count, with: user)
        block.replaceSubrange(64..<(64 + password.count), with: password)
        let key = Array(Insecure.MD5.hash(data: modulus.power(peer, secret)))
        var sealed = [UInt8](repeating: 0, count: block.count), moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, key.count, nil,
                             block, block.count, &sealed, sealed.count, &moved)
        guard status == kCCSuccess, moved == sealed.count else { return nil }
        return sealed + modulus.power(generator, secret)
    }

    static func random(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    // MARK: - 收发

    private func read(_ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error ?? LoginError.unexpected)
                }
            }
        }
    }

    private func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Mac 会不时发来光标、剪贴板之类的消息，用不着，收下丢掉；断了就收场。
    private func drain() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] _, _, complete, error in
            guard let self else { return }
            if complete || error != nil { finish() } else { drain() }
        }
    }
}

/// 收到的触摸按什么节奏交给系统。
///
/// 网络会把几次触摸挤到一起到：按下和抬起同一刻送进去，系统当没点过。所以按下后至少留 `minimumPress` 才放行抬起，
/// 后面的跟着排队。
nonisolated struct RemoteTouchPlayback {
    static let interval: TimeInterval = 1.0 / 60
    static let minimumPress: TimeInterval = 0.04

    private var queue: [RemoteTouchFrame] = []
    private var current: [UInt8: RemoteTouchContact] = [:]
    private var pressedAt: [UInt8: TimeInterval] = [:]
    private var lastReceived: TimeInterval = 0
    private var lastSent: TimeInterval = 0

    var isActive: Bool { !queue.isEmpty || !current.isEmpty }

    mutating func receive(_ frame: RemoteTouchFrame, at time: TimeInterval) {
        lastReceived = time
        queue.append(frame)
    }

    mutating func releaseAll() {
        queue = current.isEmpty ? [] : [RemoteTouchFrame(contacts: lifted)]
        pressedAt.removeAll()
    }

    /// 这一刻该送的一帧；没有返回 nil。连着调到 nil 为止。
    mutating func next(at time: TimeInterval) -> [RemoteTouchContact]? {
        if queue.isEmpty, !current.isEmpty, time - lastReceived > RemoteTouchFrame.silenceLimit { releaseAll() }
        guard let frame = queue.first else {
            guard !current.isEmpty, time - lastSent >= Self.interval * 0.9 else { return nil }
            lastSent = time
            return current.values.sorted { $0.id < $1.id }
        }
        let early = frame.contacts.contains { !$0.down && time - (pressedAt[$0.id] ?? -.infinity) < Self.minimumPress }
        guard !early else { return nil }
        queue.removeFirst()
        // 没按下过的抬起不送；少列了的手指（丢了那次抬起）补一次抬起。
        var contacts = frame.contacts.filter { $0.down || current[$0.id] != nil }
        contacts += lifted.filter { contact in !frame.contacts.contains { $0.id == contact.id } }
        for contact in contacts {
            if contact.down {
                if current[contact.id] == nil { pressedAt[contact.id] = time }
                current[contact.id] = contact
            } else {
                current[contact.id] = nil
                pressedAt[contact.id] = nil
            }
        }
        lastSent = time
        return contacts.isEmpty ? next(at: time) : contacts.sorted { $0.id < $1.id }
    }

    private var lifted: [RemoteTouchContact] {
        current.values.map { RemoteTouchContact(id: $0.id, x: $0.x, y: $0.y, down: false) }
    }
}

/// 大数模幂（奇数模，蒙哥马利乘法）。屏幕共享的登录用经典 DH，CryptoKit 只有椭圆曲线。
nonisolated struct RemoteModularPower {
    private let modulus: [UInt64]
    private let inverse: UInt64
    private let square: [UInt64]
    private let byteCount: Int

    init?(modulus bytes: [UInt8]) {
        guard let last = bytes.last, last & 1 == 1, bytes.contains(where: { $0 > 1 }) else { return nil }
        byteCount = bytes.count
        let limbs = Self.limbs(bytes, count: (bytes.count + 7) / 8)
        modulus = limbs
        var inverse: UInt64 = 1
        for _ in 0..<6 { inverse = inverse &* (2 &- limbs[0] &* inverse) }
        self.inverse = 0 &- inverse
        // R² mod n：从 1 起翻倍 2 × 64 × 位数 次。
        var value = [UInt64](repeating: 0, count: limbs.count)
        value[0] = 1
        for _ in 0..<(limbs.count * 128) { value = Self.doubled(value, modulus: limbs) }
        square = value
    }

    /// base^exponent mod n，大端，长度同模数。
    func power(_ base: [UInt8], _ exponent: [UInt8]) -> [UInt8] {
        var one = [UInt64](repeating: 0, count: modulus.count)
        one[0] = 1
        var result = multiply(one, square)
        let factor = multiply(Self.limbs(base, count: modulus.count), square)
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = multiply(result, result)
                if byte >> bit & 1 == 1 { result = multiply(result, factor) }
            }
        }
        let plain = multiply(result, one)
        let bytes = plain.reversed().flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) }
        return Array(bytes.suffix(byteCount))
    }

    private func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let n = modulus.count
        var t = [UInt64](repeating: 0, count: n + 2)
        func add(_ x: UInt64, _ y: UInt64, to value: UInt64, carry: inout UInt64) -> UInt64 {
            let product = x.multipliedFullWidth(by: y)
            let (first, o1) = product.low.addingReportingOverflow(value)
            let (second, o2) = first.addingReportingOverflow(carry)
            carry = product.high &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            return second
        }
        for i in 0..<n {
            var carry: UInt64 = 0
            for j in 0..<n { t[j] = add(a[j], b[i], to: t[j], carry: &carry) }
            var (sum, overflow) = t[n].addingReportingOverflow(carry)
            t[n] = sum
            t[n + 1] = overflow ? 1 : 0
            let m = t[0] &* inverse
            carry = 0
            _ = add(m, modulus[0], to: t[0], carry: &carry)
            for j in 1..<n { t[j - 1] = add(m, modulus[j], to: t[j], carry: &carry) }
            (sum, overflow) = t[n].addingReportingOverflow(carry)
            t[n - 1] = sum
            t[n] = t[n + 1] &+ (overflow ? 1 : 0)
        }
        return Self.reduced(Array(t[0..<n]), overflow: t[n] != 0, modulus: modulus)
    }

    private static func doubled(_ value: [UInt64], modulus: [UInt64]) -> [UInt64] {
        var result = value, carry: UInt64 = 0
        for i in result.indices {
            let next = result[i] >> 63
            result[i] = result[i] << 1 | carry
            carry = next
        }
        return reduced(result, overflow: carry != 0, modulus: modulus)
    }

    private static func reduced(_ value: [UInt64], overflow: Bool, modulus: [UInt64]) -> [UInt64] {
        var result = value, borrow: UInt64 = 0
        for i in result.indices {
            let (first, b1) = value[i].subtractingReportingOverflow(modulus[i])
            let (second, b2) = first.subtractingReportingOverflow(borrow)
            result[i] = second
            borrow = b1 || b2 ? 1 : 0
        }
        return overflow || borrow == 0 ? result : value
    }

    private static func limbs(_ bytes: [UInt8], count: Int) -> [UInt64] {
        var limbs = [UInt64](repeating: 0, count: count)
        for (index, byte) in bytes.reversed().enumerated() where index / 8 < count {
            limbs[index / 8] |= UInt64(byte) << (index % 8 * 8)
        }
        return limbs
    }
}
