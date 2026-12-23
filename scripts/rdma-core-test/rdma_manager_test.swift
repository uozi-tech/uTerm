// RDMASessionManager 的硬件无关测试：同一进程里两个 manager 各当一台 Mac（rdma_fake0 ↔ rdma_fake1 一根线，每口 3 条 QP），
// 底下是假 verbs。只测会话的归属与名额规则；收发本身见 rdma_core_test.c。
import Foundation
import IOSurface

nonisolated final class Box<T>: @unchecked Sendable { var value: T; init(_ value: T) { self.value = value } }

nonisolated func wait<T>(_ body: (@escaping @Sendable (T) -> Void) -> Void) -> T {
    let box = Box<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    body { value in
        box.value = value
        done.signal()
    }
    guard done.wait(timeout: .now() + 20) == .success else { fatalError("20 秒没有回调") }
    return box.value!
}

/// 一台 Mac 上那个共用的会话池。
nonisolated struct Mac: Sendable {
    let port: String
    let manager = RDMASessionManager()

    func prepare(_ id: UUID, sender: Bool) -> Result<LocalRDMASessionEndpoint, LocalRDMABridgeError> {
        wait { reply in
            manager.prepare(id: id.uuidString, preferredDevice: port, isSender: sender, stripBytes: 1 << 20) { data, error in
                if let data { reply(.success(try! JSONDecoder().decode(LocalRDMASessionEndpoint.self, from: data))) }
                else { reply(.failure(LocalRDMABridgeError(wire: error ?? "?"))) }
            }
        }
    }

    func connect(_ id: UUID, to peer: LocalRDMASessionEndpoint, probe: Int) -> String? {
        wait { manager.connect(id: id.uuidString, peerEndpointData: try! JSONEncoder().encode(peer), probeTimeoutMillis: probe, reply: $0) }
    }

    func attach(_ alias: UUID, peer: String, reuse: UUID? = nil) -> UUID? {
        wait { reply in
            manager.attachDuplexSession(aliasID: alias.uuidString, peerDeviceID: peer, reuseSessionID: reuse?.uuidString,
                                        ownerID: nil) { id, _, _ in reply(id.flatMap(UUID.init(uuidString:))) }
        }
    }

    func bind(_ id: UUID, peer: String) {
        let _: Bool = wait { manager.bindPeerDevice(id: id.uuidString, peerDeviceID: peer, reply: $0) }
    }

    func close(_ id: UUID) {
        let _: Bool = wait { reply in manager.close(id: id.uuidString) { reply(true) } }
    }

    func send(_ id: UUID, sequence: UInt32) -> String? {
        let surface = IOSurface(properties: [.width: 640, .height: 480, .bytesPerElement: 4, .bytesPerRow: 2560,
                                             .pixelFormat: 0x42475241])!
        let header = LocalRDMAFrameHeader(channel: 1, slot: 0, sequence: sequence, width: 640, height: 480, bytesPerRow: 2560,
                                          pixelFormat: 0x42475241, totalBytes: 2560 * 480, dirtyStripMask: 3, captureNanos: 1)
        return wait { reply in
            manager.sendFrame(id: id.uuidString, surface: surface, headerData: header.encodeWire()) { _, error in reply(error) }
        }
    }

    func receiveSequence(_ id: UUID, timeout: Int = 2000) -> UInt32? {
        wait { reply in
            manager.receiveNextFrame(id: id.uuidString, timeoutMillis: timeout) { _, data, _ in
                reply(data.flatMap { try? LocalRDMAFrameHeader.decodeWire($0) }?.sequence)
            }
        }
    }
}

nonisolated(unsafe) var failures = 0
nonisolated func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
    guard !condition else { return }
    failures += 1
    print("  FAIL rdma_manager_test.swift:\(line) \(message)")
}

nonisolated func isPortBusy(_ result: Result<LocalRDMASessionEndpoint, LocalRDMABridgeError>) -> LocalRDMAPortHolder? {
    if case .failure(.portBusy(let holder)) = result { return holder }
    return nil
}

/// A 被控、B 主控，连通一条会话。
nonisolated func connectedPair() -> (a: Mac, b: Mac, id: UUID) {
    let a = Mac(port: "rdma_fake0"), b = Mac(port: "rdma_fake1")
    let id = UUID()
    let ea = try! a.prepare(id, sender: true).get(), eb = try! b.prepare(id, sender: false).get()
    expect(b.connect(id, to: ea, probe: 0) == nil, "主控端连通")
    expect(a.connect(id, to: eb, probe: 1500) == nil, "被控端连通")
    a.bind(id, peer: "B")
    b.bind(id, peer: "A")
    return (a, b, id)
}

/// 两边的被控端同时开始协商，随后各自的主控端应对方的 offer 建会话：谁也不能把本机正在协商的那条淘汰掉（findings 14）。
nonisolated func simultaneousNegotiationKeepsBoth() {
    let a = Mac(port: "rdma_fake0"), b = Mac(port: "rdma_fake1")
    let fromA = UUID(), fromB = UUID()
    let ea = try! a.prepare(fromA, sender: true).get(), eb = try! b.prepare(fromB, sender: true).get()
    let onA = isPortBusy(a.prepare(fromB, sender: false)), onB = isPortBusy(b.prepare(fromA, sender: false))
    expect(onA == LocalRDMAPortHolder(sharedID: fromA, gidHex: ea.gidHex, isNegotiating: true, startedByLocalHost: true), "A \(onA as Any)")
    expect(onB == LocalRDMAPortHolder(sharedID: fromB, gidHex: eb.gidHex, isNegotiating: true, startedByLocalHost: true), "B \(onB as Any)")
    // 按决胜规则让一条：剩下那条要能连通。
    b.close(fromB)
    let local = b.prepare(fromA, sender: false)
    guard case .success(let peer) = local else { return expect(false, "让出之后应当建得起来：\(local)") }
    expect(b.connect(fromA, to: ea, probe: 0) == nil, "B 连通")
    expect(a.connect(fromA, to: peer, probe: 1500) == nil, "A 连通")
    a.close(fromA)
    b.close(fromA)
}

/// 建会话的那个方向先断、重连，另一个方向一直在用（findings 7）。
nonisolated func eitherDirectionCanLeaveAndComeBack() {
    let (a, b, first) = connectedPair()
    let reverse = UUID()
    expect(b.attach(reverse, peer: "A") == first, "B 被控方向复用")
    expect(a.attach(reverse, peer: "B", reuse: first) == first, "A 主控方向复用")

    // 原来那个方向两端都走。
    a.close(first)
    b.close(first)
    expect(b.send(reverse, sequence: 7) == nil, "另一个方向不受影响")
    expect(a.receiveSequence(reverse) == 7, "另一个方向收得到")

    // 它重连：还认原来的名字。
    let again = UUID()
    expect(a.attach(again, peer: "B") == first, "重连时仍以原会话 ID 相认")
    expect(b.attach(again, peer: "A", reuse: first) == first, "对端按这个 ID 找得到")
    expect(a.send(again, sequence: 8) == nil, "重连后的方向能发")
    expect(b.receiveSequence(again) == 8, "重连后的方向收得到")
    expect(isPortBusy(a.prepare(UUID(), sender: true))?.isNegotiating == false, "正在用的会话不被淘汰")

    a.close(again); b.close(again); a.close(reverse); b.close(reverse)
    expect(fake_qp_count(0) == 0 && fake_qp_count(1) == 0, "全部走光才释放 QP")
}

/// 指名的那条不在了：不能拿另一条顶替，两头会接错。
nonisolated func unknownReuseIDIsRejected() {
    let (a, b, id) = connectedPair()
    expect(b.attach(UUID(), peer: "A", reuse: UUID()) == nil, "指名的会话不存在应当拒绝")
    a.close(id)
    b.close(id)
}

/// 断了的会话既不复用，也不一直占着口。
nonisolated func deadSessionIsNotReusedAndGivesUpItsPort() {
    let (a, b, id) = connectedPair()
    fake_cut_link_set(1)
    Thread.sleep(forTimeInterval: 4)
    fake_cut_link_set(0)
    expect(a.attach(UUID(), peer: "B") == nil, "断了的会话不能再挂")
    let next = UUID()
    let started = ContinuousClock.now
    if case .failure(let error) = a.prepare(next, sender: true) { expect(false, "断了的会话应当让出端口：\(error)") }
    // 2026-12-22 真机：收拾旧会话的函数自己攥着句柄等它释放，每次白等满 5 秒，期间别的会话操作全堵着。
    let took = ContinuousClock.now - started
    expect(took < .seconds(1), "收拾断了的会话花了 \(took)")
    a.close(next); a.close(id); b.close(id)
}

/// 每种会阻塞的调用都还没返回时关会话：都要被叫醒，关闭马上完成，QP 名额当场回来。
nonisolated func closeWakesEveryBlockedCall() {
    let (a, b, id) = connectedPair()
    let returned = DispatchGroup()
    for _ in 0..<5 { returned.enter() }
    b.manager.receiveNextFrame(id: id.uuidString, timeoutMillis: 20_000) { _, _, _ in returned.leave() }
    b.manager.receiveNextInput(id: id.uuidString, timeoutMillis: 20_000) { _, _, _, _ in returned.leave() }
    a.manager.receiveNextInput(id: id.uuidString, timeoutMillis: 20_000) { _, _, _, _ in returned.leave() }
    let sink = FileHandle(forUpdatingAtPath: "/dev/null")!
    let token: UInt64 = wait { reply in
        b.manager.bulkPrepareReceive(id: id.uuidString, handle: sink, path: nil, offset: 0, length: 64 << 20) { token, _ in reply(token) }
    }
    expect(token != 0, "预挂接收")
    b.manager.bulkFinishReceive(id: id.uuidString, token: token, timeoutMillis: 20_000) { _, _ in returned.leave() }
    fake_cut_link_set(1)
    b.manager.measureRTT(id: id.uuidString, timeoutMillis: 20_000) { _, _ in returned.leave() }
    Thread.sleep(forTimeInterval: 0.1)
    let started = ContinuousClock.now
    b.close(id)
    a.close(id)
    let took = ContinuousClock.now - started
    fake_cut_link_set(0)
    expect(took < .seconds(1.5), "关闭花了 \(took)")
    expect(returned.wait(timeout: .now() + 1) == .success, "有阻塞的调用没被叫醒")
    expect(fake_qp_count(0) == 0 && fake_qp_count(1) == 0, "QP 名额没回来")
}

/// 走掉的收帧方还挂着一个等待：不能拿走下一位的第一帧。
nonisolated func departedReaderDoesNotStealFrames() {
    let (a, b, first) = connectedPair()
    let reverse = UUID()
    _ = b.attach(reverse, peer: "A")
    _ = a.attach(reverse, peer: "B", reuse: first)
    let stale = Box<UInt32?>(nil)
    let returned = DispatchSemaphore(value: 0)
    b.manager.receiveNextFrame(id: first.uuidString, timeoutMillis: 5000) { _, data, _ in
        stale.value = data.flatMap { try? LocalRDMAFrameHeader.decodeWire($0) }?.sequence
        returned.signal()
    }
    Thread.sleep(forTimeInterval: 0.1)
    b.close(first)
    a.close(first)
    expect(returned.wait(timeout: .now() + 1) == .success, "走掉的那位的等待要马上返回")
    let again = UUID()
    _ = a.attach(again, peer: "B")
    _ = b.attach(again, peer: "A", reuse: first)
    expect(a.send(again, sequence: 9) == nil, "发得出")
    expect(b.receiveSequence(again) == 9, "第一帧归新来的")
    expect(stale.value == nil, "旧的等待不该拿到帧")
    a.close(again); b.close(again); a.close(reverse); b.close(reverse)
}

/// 文件打不开只是这一次没走成，QP2 照样能用（findings 19）。
nonisolated func badPathDoesNotBreakBulk() {
    let (a, b, id) = connectedPair()
    let error: String? = wait { reply in
        a.manager.bulkSend(id: id.uuidString, handle: nil, path: "/nonexistent/file", offset: 0, length: 1 << 20,
                           transferToken: 1, timeoutMillis: 1000) { _, error in reply(error) }
    }
    expect(LocalRDMABridgeError(wire: error ?? "").isBulkSkipped, "打不开文件应当标成「这一次没走成」：\(error ?? "nil")")
    a.close(id)
    b.close(id)
}

@main
struct Main {
    static func main() {
        let filter = CommandLine.arguments.dropFirst().first
        let tests: [(String, () -> Void)] = [
            ("simultaneous_negotiation_keeps_both", simultaneousNegotiationKeepsBoth),
            ("either_direction_can_leave_and_come_back", eitherDirectionCanLeaveAndComeBack),
            ("unknown_reuse_id_is_rejected", unknownReuseIDIsRejected),
            ("dead_session_is_not_reused_and_gives_up_its_port", deadSessionIsNotReusedAndGivesUpItsPort),
            ("close_wakes_every_blocked_call", closeWakesEveryBlockedCall),
            ("departed_reader_does_not_steal_frames", departedReaderDoesNotStealFrames),
            ("bad_path_does_not_break_bulk", badPathDoesNotBreakBulk),
        ]
        for (name, body) in tests where filter.map(name.contains) ?? true {
            let before = failures
            body()
            print(failures == before ? "ok   \(name)" : "FAIL \(name)")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
