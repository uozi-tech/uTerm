import CoreGraphics
import Foundation

/// 把画布上的手指变成要发给 Mac 的触摸，三指以上留给 uTerm 自己的手势（收放键盘、切桌面）。
///
/// 手指不会同时落下，所以头一根落下后先等 `settle` 再发：这期间凑到三根就整组归手势，Mac 不会先收到一次双指点按。
nonisolated struct RemoteNativeTouchTracker {
    static let settle: TimeInterval = 0.05
    /// 等的时候走出这么远就不等了，滑动不发黏。
    static let settleDistance: CGFloat = 8

    enum Output: Equatable {
        /// 发给 Mac（`location` 是画布坐标）。
        case send([Finger])
        /// 这一组归 uTerm 的手势，直到全部抬起。
        case gesture
    }

    struct Finger: Equatable {
        var slot: UInt8
        var location: CGPoint
        var down = true
    }

    private enum Phase { case idle, settling(since: TimeInterval), sending, gesture }

    private var phase = Phase.idle
    private var fingers: [Int: Finger] = [:]
    private var starts: [Int: CGPoint] = [:]
    private var lastSent: TimeInterval = 0

    var needsTick: Bool {
        switch phase {
        case .settling, .sending: true
        case .idle, .gesture: false
        }
    }

    mutating func update(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) -> [Output] {
        switch phase {
        case .gesture:
            if touches.isEmpty { phase = .idle }
            return [.gesture]
        case .idle:
            guard !touches.isEmpty else { return [] }
            phase = .settling(since: time)
        case .settling, .sending: break
        }
        guard case .settling = phase else { return send(touches, at: time) }
        if touches.count >= 3 {
            reset(to: .gesture)
            return [.gesture]
        }
        // 等的时候就抬起了一根（快速点按）：先补上按下，再报抬起。
        let lifted = !starts.keys.allSatisfy { id in touches.contains { $0.id == id } }
        let moved = touches.contains { touch in
            starts[touch.id].map { hypot(touch.location.x - $0.x, touch.location.y - $0.y) > Self.settleDistance } ?? false
        }
        guard lifted || moved else {
            for touch in touches { track(touch) }
            return tick(at: time)
        }
        return begin(at: time) + send(touches, at: time)
    }

    /// 等够了就把按下发出去；按着不动时定期重发。
    mutating func tick(at time: TimeInterval) -> [Output] {
        switch phase {
        case .settling(let since) where time - since >= Self.settle: return begin(at: time)
        case .sending where time - lastSent >= RemoteTouchFrame.heartbeat && !fingers.isEmpty:
            lastSent = time
            return [.send(sorted)]
        default: return []
        }
    }

    /// 系统收走了触摸，或换了操作方式：已经发出去的手指全部抬起。
    mutating func cancel() -> [Output] {
        defer { reset(to: .idle) }
        guard case .sending = phase, !fingers.isEmpty else { return [] }
        return [.send(sorted.map { Finger(slot: $0.slot, location: $0.location, down: false) })]
    }

    private var sorted: [Finger] { fingers.values.sorted { $0.slot < $1.slot } }

    /// 按下发在手指落下的地方：等的那一会儿里挪动的几个点不算，点按不会偏。
    private mutating func begin(at time: TimeInterval) -> [Output] {
        phase = .sending
        lastSent = time
        return [.send(fingers.map { Finger(slot: $1.slot, location: starts[$0] ?? $1.location) }.sorted { $0.slot < $1.slot })]
    }

    private mutating func send(_ touches: [RemoteTrackpadTouch], at time: TimeInterval) -> [Output] {
        let before = sorted
        let lifted = fingers.filter { id, _ in !touches.contains { $0.id == id } }
        for id in lifted.keys {
            fingers[id] = nil
            starts[id] = nil
        }
        // 抬起的那根这一次还占着编号，新落下的不能马上用它。
        for touch in touches { track(touch, avoiding: Set(lifted.values.map(\.slot))) }
        let up = lifted.values.map { Finger(slot: $0.slot, location: $0.location, down: false) }
        let now = (sorted + up).sorted { $0.slot < $1.slot }
        if touches.isEmpty { reset(to: .idle) }
        guard now != before else { return [] }
        lastSent = time
        return [.send(now)]
    }

    private mutating func track(_ touch: RemoteTrackpadTouch, avoiding taken: Set<UInt8> = []) {
        if fingers[touch.id] != nil {
            fingers[touch.id]?.location = touch.location
            return
        }
        let used = taken.union(fingers.values.map(\.slot))
        guard used.count < RemoteTouchFrame.maxContacts,
              let slot = (0..<UInt8(RemoteTouchFrame.maxContacts)).first(where: { !used.contains($0) }) else { return }
        fingers[touch.id] = Finger(slot: slot, location: touch.location)
        starts[touch.id] = touch.location
    }

    private mutating func reset(to phase: Phase) {
        self.phase = phase
        fingers.removeAll()
        starts.removeAll()
    }
}
