import Foundation
@testable import uTerm

/// 一条仿真链路。瓶颈两种：排队（`bufferBytes`，满了尾丢）或限速器（`policerBurst`，没令牌直接丢、不排队）。
nonisolated struct RemoteSimulatedLink {
    var name: String
    /// 各时刻的带宽（秒，比特 / 秒），按时间递增。
    var capacity: [(at: Double, bps: Double)]
    var bufferBytes = 256_000.0
    var policerBurst: Double?
    /// 单程延迟与随机抖动上限（秒）。
    var delay = 0.03
    var jitter = 0.0
    var loss = 0.0
    /// 报告方向每隔 `stallEvery` 秒卡 `stallFor` 秒，卡住的报告一起到。
    var stallEvery = 0.0
    var stallFor = 0.0
    /// 两个方向每隔 `spikeEvery` 秒停 `spikeFor` 秒，停住的包按顺序一起到：Wi-Fi 网卡定期离开信道。
    var spikeEvery = 0.0
    var spikeFor = 0.0

    /// 2026-12-23 23:56 实测（MacBook Pro 的 Wi-Fi ← 公网打洞 ← Mac Studio）：约 111 Mbps 的限速器，桶深约 1.8 MB，
    /// 超了直接丢、不排队；往返 26 ms、不丢包；接收端网卡每 524 ms 停 50–75 ms。
    static let measuredNight = RemoteSimulatedLink(name: "实测深夜", capacity: [(0, 111e6)], policerBurst: 1_830_000,
                                                   delay: 0.013, spikeEvery: 0.524, spikeFor: 0.06)
    /// 同一条链路当晚 22:49–22:59（App 日志）：往返约 60 ms、丢约 2%。那时的带宽没测到，先按深夜的算。
    static let measuredPeak = RemoteSimulatedLink(name: "实测晚高峰", capacity: [(0, 111e6)], policerBurst: 1_830_000,
                                                  delay: 0.029, loss: 0.02, spikeEvery: 0.524, spikeFor: 0.06)

    /// `t` 该到的包实际什么时候到。
    func released(_ t: Double) -> Double {
        guard spikeEvery > 0 else { return t }
        let phase = t.truncatingRemainder(dividingBy: spikeEvery)
        return phase < spikeFor ? t + spikeFor - phase : t
    }

    func bps(_ t: Double) -> Double { capacity.last { $0.at <= t }?.bps ?? capacity[0].bps }
}

/// 应用侧在发什么。
nonisolated enum RemoteSimulatedLoad {
    /// 屏幕没动：每秒 2 帧小的。
    case idle
    /// 画面在动：60 fps，一帧的内容要这么多字节才清楚（编码器按预算压，最多压到四分之一）。
    case motion(bytes: Int)
    /// 拉文件：发送队列一直有东西。
    case bulk
}

nonisolated struct RemoteSimulationResult {
    var frames = 0, delivered = 0, lost = 0
    var latencies: [Double] = []
    /// 相邻两帧到齐隔得最久的一次（秒）。
    var longestStall = 0.0, lastShown: Double?
    var bytesDelivered = 0.0, packetsSent = 0, packetsLost = 0
    var finalPace = 0.0, peakPace = 0.0, bulkBytes = 0.0
    func percentile(_ p: Double) -> Double {
        let s = latencies.sorted(); return s.isEmpty ? .infinity : s[min(s.count - 1, Int(Double(s.count) * p))]
    }
    var wireLoss: Double { Double(packetsLost) / Double(max(1, packetsSent)) }
}

/// 发送节奏的离散事件仿真：生产代码的 `RemoteLinkEstimator` + `RemoteDatagramPacer` → 瓶颈 → 对端每 50 ms 一份报告，
/// 按 0.5 ms 一步推进，不等墙钟，同一个种子结果不变。纠错、重传、在途上限按生产代码的 `RemoteLossPolicy` 简化。
///
/// 改节奏算法先在这里逐项对照：真机上只有眼前这一种网络，弱网矩阵一格要跑十几秒。它只管节奏，编码器、
/// 解码、抖动缓冲不在里面，结论还要拿弱网矩阵和真机核。
nonisolated struct RemoteLinkSimulation {
    let link: RemoteSimulatedLink
    let phases: [(seconds: Double, load: RemoteSimulatedLoad)]
    var seed: UInt64 = 1
    static let payload = 1175

    private struct Packet { var seq: UInt64; var bytes: Int; var frame: (Int, Int); var arrive: Double }

    mutating func random() -> Double {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var z = seed
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(UInt64(1) << 53)
    }

    /// `measureFrom`：只统计从第几段开始的帧。
    mutating func run(config: RemoteLinkEstimator.Config = .init(), measureFrom: Int = 0) -> RemoteSimulationResult {
        let start: UInt64 = 1_000_000_000
        func nanos(_ t: Double) -> UInt64 { start + UInt64(t * 1e9) }
        var estimator = RemoteLinkEstimator(config: config, now: start)
        var pacer = RemoteDatagramPacer(rate: estimator.pacingRate, now: start)
        var result = RemoteSimulationResult()
        var flight: [Packet] = [], flightHead = 0
        var jittered: [Packet] = []
        var nacks: [(at: Double, frame: (Int, Int), bytes: Int)] = []
        var reports: [(at: Double, report: RemoteLinkReport)] = []
        struct Frame { var born: Double; var need: [Int]; var open: Int; var bytes: Int; var measured: Bool }
        var frames: [Int: Frame] = [:]
        var acks: [(at: Double, bytes: Int)] = []
        var nextFrame = 0, seq: UInt64 = 0, inflight = 0
        var highest: UInt64 = 0, packets: UInt64 = 0, received: UInt64 = 0, latest: (seq: UInt64, at: Double) = (0, 0)
        var linkFree = 0.0, tokens = link.policerBurst ?? 0, tokensAt = 0.0
        var nextReport = 0.05, dirty = false
        var frameDue = 0.0, t = 0.0, phaseStart = 0.0, phase = 0
        var bounds: [Double] = []; for p in phases { phaseStart += p.seconds; bounds.append(phaseStart) }
        let total = phaseStart + 1.5
        let step = 0.0005
        // 载荷共用一个 Data，帧号和纠错组号记在并行的队列里（节拍器每个优先级都先进先出）。
        let full = Data(count: Self.payload)
        var mediaFrames: [(Int, Int)] = [], mediaHead = 0, retransmitFrames: [(Int, Int)] = [], retransmitHead = 0

        while t < total {
            while phase < phases.count - 1, t >= bounds[phase] { phase += 1; frameDue = t }
            let now = nanos(t)
            // 应用
            if t < bounds.last! {
                var size = 0, interval = 0.5
                switch phases[phase].load {
                case .idle: size = 3_000
                case .motion(let content):
                    interval = 1 / 60
                    let share = RemoteLossPolicy.videoShare(pacingRate: estimator.pacingRate) / 8 / 60
                    size = min(content, max(content / 4, Int(share)))
                case .bulk:
                    interval = .infinity
                    while pacer.queuedMediaBytes < 400_000 {
                        pacer.enqueue(.media, full, priority: .media); mediaFrames.append((-1, 0))
                    }
                }
                if t >= frameDue, interval.isFinite {
                    frameDue += interval
                    if phase >= measureFrom { result.frames += 1 }
                    let cap = RemoteLossPolicy.inflightByteCap(pacingRate: estimator.pacingRate,
                                                               roundTripNanos: estimator.state.roundTripNanos)
                    if inflight == 0 || inflight + size <= min(cap, 4_000_000) {
                        let count = max(1, (size + Self.payload - 1) / Self.payload)
                        let fec = RemoteLossPolicy.fecGroupSize(lossRate: estimator.state.lossRate,
                                                                roundTripNanos: estimator.state.roundTripNanos)
                        let group = fec > 0 ? fec : count
                        var need: [Int] = []
                        var left = count
                        while left > 0 {
                            let n = min(group, left)
                            for _ in 0..<(fec > 0 ? n + 1 : n) {
                                pacer.enqueue(.media, full, priority: .media); mediaFrames.append((nextFrame, need.count))
                            }
                            need.append(n); left -= n
                        }
                        frames[nextFrame] = Frame(born: t, need: need, open: need.count, bytes: size, measured: phase >= measureFrom)
                        inflight += size
                        nextFrame += 1
                    }
                }
            }
            while let first = nacks.first, first.at <= t {
                nacks.removeFirst()
                if let f = frames[first.frame.0], f.need[first.frame.1] > 0 {
                    pacer.enqueue(.media, full, priority: .retransmit); retransmitFrames.append(first.frame)
                }
            }
            while let first = acks.first, first.at <= t { acks.removeFirst(); inflight = max(0, inflight - first.bytes) }
            // 收报告
            var changed = false
            while let first = reports.first, first.at <= t {
                reports.removeFirst()
                if estimator.record(first.report, now: now) { changed = true }
            }
            if changed { pacer.rate = estimator.pacingRate }
            pacer.burstSeconds = estimator.burstSeconds
            // 发
            let retransmitsBefore = pacer.retransmitSent, mediaBefore = pacer.mediaSent
            var r = retransmitsBefore, m = mediaBefore
            while let (_, payload) = pacer.next(now: now) {
                seq += 1
                let bytes = payload.count + RemoteDatagramCipher.overhead
                var frame = (-1, 0)
                if pacer.retransmitSent > r { r += 1; frame = retransmitFrames[retransmitHead]; retransmitHead += 1 }
                else if pacer.mediaSent > m { m += 1; frame = mediaFrames[mediaHead]; mediaHead += 1 }
                estimator.recordSent(sequence: seq, now: now, bytes: bytes)
                result.packetsSent += 1
                // 瓶颈
                let rate = link.bps(t) / 8
                var arrive: Double? = nil
                if let burst = link.policerBurst {
                    tokens = min(burst, tokens + (t - tokensAt) * rate); tokensAt = t
                    if tokens >= Double(bytes) { tokens -= Double(bytes); arrive = t + link.delay }
                } else {
                    let backlog = max(0, linkFree - t) * rate
                    if backlog + Double(bytes) <= link.bufferBytes {
                        linkFree = max(t, linkFree) + Double(bytes) / rate
                        arrive = linkFree + link.delay
                    }
                }
                if random() < link.loss { arrive = nil }
                if let arrive {
                    let packet = Packet(seq: seq, bytes: bytes, frame: frame, arrive: link.released(arrive + random() * link.jitter))
                    if link.jitter > 0 { jittered.append(packet) } else { flight.append(packet) }
                } else {
                    result.packetsLost += 1
                    // 对端看到缺口、要重传：约一个往返后回到这里。
                    if frame.0 >= 0 { nacks.append((t + link.delay * 2 + link.jitter + max(0, linkFree - t) + 0.012, frame, bytes)) }
                }
            }
            if nacks.count > 1 { nacks.sort { $0.at < $1.at } }
            if !pacer.isEmpty { estimator.noteBacklog() }
            // 到
            func land(_ p: Packet) {
                highest = max(highest, p.seq); packets += 1; received += UInt64(p.bytes); latest = (p.seq, t); dirty = true
                result.bytesDelivered += Double(p.bytes)
                if p.frame.0 < 0 { result.bulkBytes += Double(p.bytes); return }
                guard var f = frames[p.frame.0], f.need[p.frame.1] > 0 else { return }
                f.need[p.frame.1] -= 1
                if f.need[p.frame.1] == 0 { f.open -= 1 }
                if f.open == 0 {
                    if f.measured {
                        result.delivered += 1
                        result.latencies.append(t - f.born)
                        if let lastShown = result.lastShown { result.longestStall = max(result.longestStall, t - lastShown) }
                        result.lastShown = t
                    }
                    acks.append((t + link.delay, f.bytes)); frames[p.frame.0] = nil
                } else { frames[p.frame.0] = f }
            }
            while flightHead < flight.count, flight[flightHead].arrive <= t { land(flight[flightHead]); flightHead += 1 }
            if flightHead > 8192 { flight.removeFirst(flightHead); flightHead = 0 }
            if !jittered.isEmpty {
                let due = jittered.filter { $0.arrive <= t }
                if !due.isEmpty { jittered.removeAll { $0.arrive <= t }; due.sorted { $0.arrive < $1.arrive }.forEach(land) }
            }
            // 报告与过期
            if t >= nextReport {
                nextReport += 0.05
                if dirty {
                    dirty = false
                    var at = link.released(t + link.delay + random() * link.jitter)
                    if link.stallEvery > 0 {
                        let phase = at.truncatingRemainder(dividingBy: link.stallEvery)
                        if phase < link.stallFor { at += link.stallFor - phase }
                    }
                    reports.append((max(at, reports.last?.at ?? 0), RemoteLinkReport(
                        highestSequence: highest, packets: packets, bytes: received, echoSequence: latest.seq,
                        echoHeldMicros: UInt32((t - latest.at) * 1e6))))
                }
                for (id, f) in frames where t - f.born > 1.5 {
                    if f.measured { result.lost += 1 }
                    acks.append((t, f.bytes)); frames[id] = nil
                }
            }
            result.peakPace = max(result.peakPace, estimator.pacingRate * 8 / 1e6)
            t += step
        }
        result.finalPace = estimator.pacingRate * 8 / 1e6
        return result
    }
}
