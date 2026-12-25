#if os(macOS)
import CoreGraphics
import Foundation
import os

// 跨屏键鼠中继的热路径：事件 tap 线程 → 链路 → 目标端链路队列 → 注入。
// 握手（授权、能不能注入）走 95 号的 JSON；握过手之后逐事件走这里的定长二进制，全程不经主线程。

/// 逐事件的线格式。放在 95 号消息的负载里：首字节 `magic`，JSON 的首字节是 `{`，不会混。
/// 只发给回过 `.pointerRelayAccept` 的对端，所以不必顾及不认得它的旧版本。
nonisolated enum RemoteScreenBridgeRelayWire {
    static let magic: UInt8 = 0xB5
    /// App → 远控进程的注入请求（多一个算好的全局坐标）。
    static let injectionMagic: UInt8 = 0xB6
    private static let ackFlag: UInt8 = 0x80

    struct Packet: Equatable, Sendable {
        /// 哪一次中继（握手时源端随机取的号）。上一次中继里迟到的事件靠它丢掉。
        var session: UInt32
        var sequence: UInt32
        /// 源端要目标端回一声「还在、注入得进去」。
        var wantsAck = false
        var event: RemoteScreenBridgePointerEvent
    }

    static func isRelay(_ payload: Data) -> Bool { payload.first == magic }

    static func encode(_ packet: Packet) -> Data {
        var writer = Writer(capacity: 32)
        writer.put(magic)
        writer.put(tag(of: packet.event.kind) | (packet.wantsAck ? ackFlag : 0))
        writer.put(packet.session)
        writer.put(packet.sequence)
        writer.put(event: packet.event)
        return writer.data
    }

    /// 长度不对、种类不认得、数值不合法都返回 nil。
    static func decode(_ payload: Data) -> Packet? {
        var reader = Reader(payload)
        guard reader.byte() == magic, let head = reader.byte(), let kind = kind(of: head & ~ackFlag),
              let session = reader.word(), let sequence = reader.word(),
              let event = reader.event(kind: kind), reader.isAtEnd else { return nil }
        return Packet(session: session, sequence: sequence, wantsAck: head & ackFlag != 0, event: event)
    }

    static func encodeInjection(point: CGPoint, event: RemoteScreenBridgePointerEvent) -> Data {
        var writer = Writer(capacity: 32)
        writer.put(injectionMagic)
        writer.put(tag(of: event.kind))
        writer.put(Float(point.x))
        writer.put(Float(point.y))
        writer.put(event: event)
        return writer.data
    }

    static func decodeInjection(_ payload: Data) -> (point: CGPoint, event: RemoteScreenBridgePointerEvent)? {
        var reader = Reader(payload)
        guard reader.byte() == injectionMagic, let head = reader.byte(), let kind = kind(of: head),
              let x = reader.float(limit: RemoteScreenBridgeLimits.coordinate),
              let y = reader.float(limit: RemoteScreenBridgeLimits.coordinate),
              let event = reader.event(kind: kind), reader.isAtEnd else { return nil }
        return (CGPoint(x: x, y: y), event)
    }

    private static func tag(of kind: RemoteScreenBridgePointerEvent.Kind) -> UInt8 {
        switch kind {
        case .move: 1
        case .button: 2
        case .scroll: 3
        case .key: 4
        case .flags: 5
        case .gesture: 6
        }
    }

    private static func kind(of tag: UInt8) -> RemoteScreenBridgePointerEvent.Kind? {
        switch tag {
        case 1: .move
        case 2: .button
        case 3: .scroll
        case 4: .key
        case 5: .flags
        case 6: .gesture
        default: nil
        }
    }

    private struct Writer {
        private(set) var data: Data

        init(capacity: Int) { data = Data(capacity: capacity) }

        mutating func put(_ value: UInt8) { data.append(value) }
        mutating func put(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        mutating func put(_ value: Float) { put(value.bitPattern) }

        mutating func put(event: RemoteScreenBridgePointerEvent) {
            put(UInt32(truncatingIfNeeded: event.modifiersRaw))
            switch event.kind {
            case .move:
                put(Float(event.deltaX))
                put(Float(event.deltaY))
            case .button:
                put(Float(event.deltaX))
                put(Float(event.deltaY))
                put(event.button)
                put(UInt8(event.down ? 1 : 0))
                put(UInt8(clamping: event.clickCount))
            case .scroll:
                put(Float(event.scrollDX))
                put(Float(event.scrollDY))
                put(UInt8(truncatingIfNeeded: event.scrollPhaseRaw))
                put(UInt8(truncatingIfNeeded: event.scrollMomentumRaw))
                put(UInt8(event.scrollPrecise ? 1 : 0))
            case .key:
                put(event.keyCode)
                put(UInt8(event.down ? 1 : 0) | UInt8(event.isRepeat ? 2 : 0))
            case .flags:
                put(event.keyCode)
            case .gesture:
                put(UInt16(clamping: event.gesture.count))
                data.append(event.gesture)
            }
        }
    }

    private struct Reader {
        private let data: Data
        private var offset = 0

        init(_ data: Data) { self.data = data }

        var isAtEnd: Bool { offset == data.count }

        mutating func byte() -> UInt8? {
            guard offset < data.count else { return nil }
            defer { offset += 1 }
            return data[data.startIndex + offset]
        }

        mutating func bytes(_ count: Int) -> Data? {
            guard offset + count <= data.count else { return nil }
            defer { offset += count }
            let start = data.startIndex + offset
            return Data(data[start..<start + count])
        }

        mutating func half() -> UInt16? {
            guard let low = byte(), let high = byte() else { return nil }
            return UInt16(low) | UInt16(high) << 8
        }

        mutating func word() -> UInt32? {
            guard let low = half(), let high = half() else { return nil }
            return UInt32(low) | UInt32(high) << 16
        }

        mutating func float(limit: Double) -> Double? {
            guard let bits = word() else { return nil }
            return RemoteScreenBridgeLimits.clamped(Double(Float(bitPattern: bits)), limit)
        }

        mutating func event(kind: RemoteScreenBridgePointerEvent.Kind) -> RemoteScreenBridgePointerEvent? {
            guard let modifiers = word() else { return nil }
            var event = RemoteScreenBridgePointerEvent(kind: kind, modifiersRaw: UInt64(modifiers))
            let limit = RemoteScreenBridgeLimits.delta
            switch kind {
            case .move:
                guard let dx = float(limit: limit), let dy = float(limit: limit) else { return nil }
                (event.deltaX, event.deltaY) = (dx, dy)
            case .button:
                guard let dx = float(limit: limit), let dy = float(limit: limit),
                      let button = byte(), let down = byte(), let clicks = byte() else { return nil }
                (event.deltaX, event.deltaY) = (dx, dy)
                event.button = button
                event.down = down != 0
                event.clickCount = Int(clicks)
            case .scroll:
                guard let dx = float(limit: limit), let dy = float(limit: limit),
                      let phase = byte(), let momentum = byte(), let precise = byte() else { return nil }
                (event.scrollDX, event.scrollDY) = (dx, dy)
                event.scrollPhaseRaw = UInt32(phase)
                event.scrollMomentumRaw = UInt32(momentum)
                event.scrollPrecise = precise != 0
            case .key:
                guard let code = half(), let bits = byte() else { return nil }
                event.keyCode = code
                event.down = bits & 1 != 0
                event.isRepeat = bits & 2 != 0
            case .flags:
                guard let code = half() else { return nil }
                event.keyCode = code
            case .gesture:
                guard let count = half(), let bytes = bytes(Int(count)) else { return nil }
                event.gesture = bytes
            }
            return event.sanitized()
        }
    }
}

/// 源端出口：事件 tap 线程直接调，不经主线程。
///
/// - 移动：链路上已有 `maxMovesInFlight` 条没被接走时攒着，接走一条就把攒的合成一条补发。
/// - 按键、点击、滚轮、手势、修饰键：先送出攒着的移动，再送自己，一条都不合并、不丢，先后不变。
/// - 每隔 `ackInterval` 在事件上带一个「请回一声」；`ackDeadline` 内没回就调 `onSilent`（对端卡住或注入不进去），
///   由它放开键鼠。配置了 `keepaliveInterval` 时，空闲超过间隔会发一条零位移保活探针确认对端存活。
nonisolated final class RemoteScreenBridgeRelayOutbox: @unchecked Sendable {
    /// 把一条负载交给链路；链路接走后调 `done`（不能在这次调用里同步调）。
    typealias Transmit = @Sendable (_ payload: Data, _ done: @escaping @Sendable () -> Void) -> Void

    static let maxMovesInFlight = 2
    static let ackInterval: Duration = .milliseconds(500)
    static let ackDeadline: Duration = .milliseconds(1500)
    static let defaultKeepaliveInterval: Duration = .seconds(2)

    let session: UInt32
    private let transmit: Transmit
    private let onSilent: @Sendable () -> Void
    private let ackDeadline: Duration
    private let lock = NSLock()
    // 以下都在 `lock` 里读写。交给链路也在锁里做：两个线程同时进来时先后才不会反。
    private var sequence: UInt32 = 0
    private var movesInFlight = 0
    private var pendingMove: RemoteScreenBridgePointerEvent?
    private var isClosed = false
    private var awaitingAck: UInt32?
    private var lastAckRequest: ContinuousClock.Instant?
    private var lastActivity: ContinuousClock.Instant = .now
    private var keepaliveTimer: DispatchSourceTimer?
    private var stats = Stats()

    /// 一次中继的账，结束时记一行日志：掉帧、卡顿先看这里。
    struct Stats: Sendable {
        var events = 0
        /// 链路没来得及接走、并进下一条的移动。
        var mergedMoves = 0
        /// 约每半秒量一次的来回（毫秒）。
        var roundTrips: [Double] = []

        var summary: String {
            let sorted = roundTrips.sorted()
            let trip = sorted.isEmpty ? "没量到" : String(format: "中位 %.1f ms、最慢 %.1f ms", sorted[sorted.count / 2], sorted[sorted.count - 1])
            return "\(events) 个事件，合并了 \(mergedMoves) 个移动，来回\(trip)"
        }
    }

    init(session: UInt32,
         ackDeadline: Duration = RemoteScreenBridgeRelayOutbox.ackDeadline,
         keepaliveInterval: Duration? = nil,
         transmit: @escaping Transmit,
         onSilent: @escaping @Sendable () -> Void) {
        self.session = session
        self.ackDeadline = ackDeadline
        self.transmit = transmit
        self.onSilent = onSilent
        if let interval = keepaliveInterval {
            let seconds = Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18
            if seconds > 0 {
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(50))
                timer.setEventHandler { [weak self] in
                    self?.sendKeepaliveIfIdle(interval: interval)
                }
                keepaliveTimer = timer
                timer.resume()
            }
        }
    }

    deinit {
        keepaliveTimer?.cancel()
    }

    func send(_ event: RemoteScreenBridgePointerEvent) {
        lock.withLock {
            guard !isClosed else { return }
            stats.events += 1
            guard event.kind == .move else {
                flushMoveLocked()
                transmitLocked(event)
                return
            }
            if var pending = pendingMove {
                pending.deltaX += event.deltaX
                pending.deltaY += event.deltaY
                pending.modifiersRaw = event.modifiersRaw
                pendingMove = pending
                stats.mergedMoves += 1
            } else {
                pendingMove = event
            }
            if movesInFlight < Self.maxMovesInFlight { flushMoveLocked() }
        }
    }

    /// 对端回了带 `sequence` 的那一声。
    func acknowledge(_ sequence: UInt32) {
        lock.withLock {
            guard awaitingAck == sequence else { return }
            awaitingAck = nil
            if let asked = lastAckRequest { stats.roundTrips.append((ContinuousClock.now - asked) / .milliseconds(1)) }
        }
    }

    @discardableResult
    func close() -> Stats {
        lock.withLock {
            isClosed = true
            keepaliveTimer?.cancel()
            keepaliveTimer = nil
            pendingMove = nil
            awaitingAck = nil
            return stats
        }
    }

    private func sendKeepaliveIfIdle(interval: Duration) {
        lock.withLock {
            guard !isClosed, awaitingAck == nil, movesInFlight == 0, pendingMove == nil,
                  ContinuousClock.now - lastActivity >= interval else { return }
            transmitLocked(RemoteScreenBridgePointerEvent(kind: .move, deltaX: 0, deltaY: 0), forcesAck: true)
        }
    }

    private func flushMoveLocked() {
        guard let move = pendingMove else { return }
        pendingMove = nil
        movesInFlight += 1
        transmitLocked(move) { [weak self] in self?.moveTaken() }
    }

    private func moveTaken() {
        lock.withLock {
            movesInFlight -= 1
            if !isClosed, movesInFlight < Self.maxMovesInFlight { flushMoveLocked() }
        }
    }

    private func transmitLocked(_ event: RemoteScreenBridgePointerEvent, forcesAck: Bool = false, done: @escaping @Sendable () -> Void = {}) {
        sequence &+= 1
        var packet = RemoteScreenBridgeRelayWire.Packet(session: session, sequence: sequence, event: event)
        let now = ContinuousClock.now
        lastActivity = now
        if awaitingAck == nil, forcesAck || (lastAckRequest.map({ now - $0 >= Self.ackInterval }) ?? true) {
            packet.wantsAck = true
            awaitingAck = sequence
            lastAckRequest = now
            watch(sequence)
        }
        transmit(RemoteScreenBridgeRelayWire.encode(packet), done)
    }

    private func watch(_ asked: UInt32) {
        let seconds = Double(ackDeadline.components.seconds) + Double(ackDeadline.components.attoseconds) / 1e18
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.lock.withLock({ !self.isClosed && self.awaitingAck == asked }) else { return }
            self.onSilent()
        }
    }
}

/// 目标端：把源端的相对移动累加成本机坐标，推给注入端；推回接缝就交还。
/// `receive` 在链路队列上调，不经主线程；几何在接管那一刻定好，显示器变了由外面 `updateScreens`。
nonisolated final class RemoteScreenBridgePointerReceiver: @unchecked Sendable {
    struct Geometry: Equatable, Sendable {
        var seamEdge: RemoteScreenEdge
        var seamFrame: CGRect
        var peerSize: CGSize
        var alignmentOffset: Double
        /// 本机全部物理屏。
        var screens: [CGRect]
    }

    /// 注入一条（`RemoteScreenBridgeRelayWire.encodeInjection`）。`ack` 不为 nil 时注入完要替源端回一声。
    typealias Inject = @Sendable (_ payload: Data, _ ack: UInt32?) -> Void

    let session: UInt32
    private let inject: Inject
    /// 推回了源端：参数是源端接缝屏上的重入点。只调一次，之后的事件都丢掉。
    private let onExit: @Sendable (CGPoint) -> Void
    private let onMove: @Sendable (CGPoint) -> Void
    private let lock = NSLock()
    private var geometry: Geometry
    private var cursor: CGPoint
    private var pressed: UInt32 = 0
    private var lastSequence: UInt32 = 0
    private var isStopped = false
    /// 左键按着、拖的是从源端带过来的文件：能去任何一块屏，推回接缝也放行（算取消）。松手之后就和平常一样。
    private var carriesFiles: Bool

    init(session: UInt32, geometry: Geometry, cursor: CGPoint, carriesFiles: Bool = false, inject: @escaping Inject,
         onExit: @escaping @Sendable (CGPoint) -> Void, onMove: @escaping @Sendable (CGPoint) -> Void = { _ in }) {
        self.session = session
        self.geometry = geometry
        self.cursor = cursor
        self.carriesFiles = carriesFiles
        self.inject = inject
        self.onExit = onExit
        self.onMove = onMove
    }

    func stop() { lock.withLock { isStopped = true } }

    func updateScreens(_ screens: [CGRect]) { lock.withLock { geometry.screens = screens } }

    func receive(_ payload: Data) {
        guard let packet = RemoteScreenBridgeRelayWire.decode(payload), packet.session == session else { return }
        enum Step { case drop, exit(CGPoint, last: CGPoint), inject(CGPoint) }
        let event = packet.event
        let step: Step = lock.withLock {
            // 链路保序；重复的、旧的丢掉。
            guard !isStopped, packet.sequence > lastSequence else { return .drop }
            lastSequence = packet.sequence
            if event.kind == .button {
                let bit: UInt32 = 1 << UInt32(event.button)
                if event.down { pressed |= bit } else { pressed &= ~bit }
                if event.button == 0, !event.down { carriesFiles = false }
            }
            guard event.deltaX != 0 || event.deltaY != 0 else { return .inject(cursor) }
            let candidate = CGPoint(x: cursor.x + event.deltaX, y: cursor.y + event.deltaY)
            if !isBound,
               RemoteScreenBridgeGeometry.outwardPush(of: candidate, beyond: geometry.seamFrame, edge: geometry.seamEdge) > 0,
               carriesFiles || RemoteScreenBridgeGeometry.isWithinSeamSpan(
                   point: candidate, localScreen: geometry.seamFrame, peerSize: geometry.peerSize,
                   edge: geometry.seamEdge, alignmentOffset: geometry.alignmentOffset
               ) {
                isStopped = true
                return .exit(reentry(from: candidate), last: Self.clamp(candidate, to: geometry.seamFrame.insetBy(dx: 1, dy: 1)))
            }
            cursor = clamped(candidate)
            return .inject(cursor)
        }
        switch step {
        case .drop:
            break
        case .exit(let point, let last):
            // 一步可能跨好几十点：先走到边上再交还，不然指针停在离边一截的地方，像撞了墙。
            inject(RemoteScreenBridgeRelayWire.encodeInjection(point: last, event: event), nil)
            onMove(last)
            onExit(point)
        case .inject(let point):
            inject(RemoteScreenBridgeRelayWire.encodeInjection(point: point, event: event), packet.wantsAck ? packet.sequence : nil)
            if event.kind == .move, event.deltaX != 0 || event.deltaY != 0 { onMove(point) }
        }
    }

    /// 按着键在拖本机的东西：不出接缝屏。
    private var isBound: Bool { pressed != 0 && !carriesFiles }

    /// 按着键拖窗口时夹在接缝屏里、允许贴到边上 0.5 点（好让本机的拖拽检测看见「贴边」）；空手时夹在离它最近的屏里。
    private func clamped(_ point: CGPoint) -> CGPoint {
        if isBound { return Self.clamp(point, to: geometry.seamFrame.insetBy(dx: 0.5, dy: 0.5)) }
        if geometry.screens.contains(where: { $0.contains(point) }) { return point }
        let nearest = geometry.screens.min { distance(point, $0) < distance(point, $1) } ?? geometry.seamFrame
        return Self.clamp(point, to: nearest.insetBy(dx: 1, dy: 1))
    }

    private func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        let near = Self.clamp(point, to: rect)
        return hypot(point.x - near.x, point.y - near.y)
    }

    private static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, rect.minX), rect.maxX), y: min(max(point.y, rect.minY), rect.maxY))
    }

    private func reentry(from candidate: CGPoint) -> CGPoint {
        let peer = CGRect(origin: .zero, size: geometry.peerSize)
        let raw = RemoteScreenBridgeGeometry.projectToPeer(
            windowFrame: CGRect(origin: candidate, size: CGSize(width: 1, height: 1)), localScreen: geometry.seamFrame,
            peerScreen: peer, edge: geometry.seamEdge, alignmentOffset: geometry.alignmentOffset).origin
        return RemoteScreenBridgeGeometry.clampedAwayFromSeamHotZone(raw, in: peer, seamEdge: geometry.seamEdge.opposite,
                                                                     minSeamInset: 4)
    }
}

/// 目标端不接受中继的原因（`RemoteScreenBridgeDragEvent.relayRefusal`）。
nonisolated enum RemoteScreenBridgeRelayRefusal: String, Codable, Sendable {
    /// 那台 Mac 上没有允许本机的键鼠操作它。
    case notAllowed
    /// 那台 Mac 关着远程桌面。
    case desktopOff
    /// 那台 Mac 锁着屏，或切到了别的用户。
    case locked
    /// 那台 Mac 上的 uTerm 没有「辅助功能」授权。
    case noAccessibility
    /// 其它：远控进程没在跑、跨屏关着、版本太旧。
    case unavailable
}

/// 注入端的入口（远控进程的 XPC 代理，或本进程里的注入器）。任何线程可调，先调的先注入。
nonisolated protocol RemoteScreenBridgeRelaySink: Sendable {
    func deliver(_ injection: Data)
    /// 注入并回「注入得进去吗」。
    func deliver(_ injection: Data, reply: @escaping @Sendable (Bool) -> Void)
}
/// 对端把窗口拖进来时，逐帧的指针从连接队列直接送到远控进程。每次拖动一份。
nonisolated final class RemoteScreenBridgePeekRoute: Sendable {
    private struct State { var last: UInt64 = 0; var isShowing = false }

    let macID: String
    let windowID: UInt32
    private let peerID: UUID
    private let origin: CGPoint
    private let sink: @Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(macID: String, windowID: UInt32, peerID: UUID, origin: CGPoint,
         sink: @escaping @Sendable (RemoteScreenBridgeCursorStateUpdate) -> Void) {
        self.macID = macID
        self.windowID = windowID
        self.peerID = peerID
        self.origin = origin
        self.sink = sink
    }

    func receive(_ payload: Data) {
        guard let event = try? RemoteJSON.decode(RemoteScreenBridgeDragEvent.self, from: payload).sanitized(),
              event.phase == .peek, event.windowID == windowID else { return }
        let point = event.cursorOnPeer.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
        let moves = state.withLock { state in
            guard event.sequence > state.last else { return false }
            state.last = event.sequence
            defer { state.isShowing = point != nil }
            return point != nil || state.isShowing
        }
        if moves { sink(RemoteScreenBridgeCursorStateUpdate(action: .inboundPeekCursor, peerID: peerID, point: point)) }
    }

    /// 主线程后来才轮到的那一条，这里是不是已经处理过了。
    func covers(_ sequence: UInt64, windowID: UInt32) -> Bool {
        windowID == self.windowID && sequence <= state.withLock { $0.last }
    }
}
#endif
