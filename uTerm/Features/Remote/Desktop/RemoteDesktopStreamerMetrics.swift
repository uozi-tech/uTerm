import Foundation

/// 剪贴板回传记的账：看过的版本号、有没有粘贴正在写剪贴板。连接队列和剪贴板队列都会碰，带锁。
nonisolated final class RemoteClipboardWatchState: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    private var pastes = 0

    func setSeen(_ change: Int) {
        lock.lock(); defer { lock.unlock() }
        seen = change
    }

    /// 这个版本号还没看过（不记账）。
    func isNew(_ change: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pastes == 0 && change != seen
    }

    /// 这个版本号是新的、而且不是我们自己粘贴写进去的：记成看过，返回 true（该去读了）。
    func shouldRead(change: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pastes == 0, change != seen else { return false }
        seen = change
        return true
    }

    func beginPaste() {
        lock.lock(); defer { lock.unlock() }
        pastes += 1
    }

    func endPaste(seen change: Int) {
        lock.lock(); defer { lock.unlock() }
        pastes = max(0, pastes - 1)
        seen = change
    }
}

/// 发送端读数（探针与设置页用）：编码耗时、采集到手机解码完的往返、码率、丢帧。
nonisolated final class RemoteDesktopStreamerStats: @unchecked Sendable {
    struct Snapshot: Sendable {
        var captured = 0
        var sent = 0
        var keyframes = 0
        var refines = 0
        var congestionDrops = 0
        /// 码控主动丢掉的帧（编码器为守住码率不出这一帧）。
        var encoderDrops = 0
        /// 等到时限也没收齐的帧（公网直连才有）。
        var lostFrames = 0
        var fecGroupSizes: [Int] = []
        var bytes = 0
        var bitrate = 0
        var bitrateHistory: [Int] = []
        /// 编码耗时（ns），最近 600 帧。
        var encodeNanos: [UInt64] = []
        /// 采集 → 手机解码完并确认回到 Mac（ns），最近 600 帧。
        var roundTripNanos: [UInt64] = []
        var decodeMicros: [UInt32] = []
    }

    private let lock = NSLock()
    private var value = Snapshot()
    private static let window = 600

    func recordCapture() { lock.lock(); value.captured += 1; lock.unlock() }
    func recordDrop() { lock.lock(); value.congestionDrops += 1; lock.unlock() }
    func recordEncoderDrop() { lock.lock(); value.encoderDrops += 1; lock.unlock() }
    func recordLostFrames(_ count: Int) { lock.lock(); value.lostFrames += count; lock.unlock() }
    func recordFEC(_ groupSize: Int) { lock.lock(); value.fecGroupSizes.append(groupSize); lock.unlock() }

    func setBitrate(_ bitrate: Int) {
        lock.lock(); defer { lock.unlock() }
        guard bitrate != value.bitrate else { return }
        value.bitrate = bitrate
        value.bitrateHistory.append(bitrate)
    }

    func recordFrame(bytes: Int, encodeNanos: UInt64, keyframe: Bool, refine: Bool) {
        lock.lock(); defer { lock.unlock() }
        value.sent += 1
        value.bytes += bytes
        if keyframe { value.keyframes += 1 }
        if refine { value.refines += 1 }
        Self.push(&value.encodeNanos, encodeNanos)
    }

    func recordAck(latencyNanos: UInt64, decodeMicros: UInt32) {
        lock.lock(); defer { lock.unlock() }
        Self.push(&value.roundTripNanos, latencyNanos)
        Self.push(&value.decodeMicros, decodeMicros)
    }

    private static func push<T>(_ array: inout [T], _ element: T) {
        array.append(element)
        if array.count > window { array.removeFirst(array.count - window) }
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// 连接队列上的桌面消息分发：确认、输入、关键帧请求直接交给对应通道的发送端，不经主线程。
/// 发送端只在开流成功后挂上来，所以「没通过配对的连接发桌面输入」在这里自然落空。
nonisolated final class RemoteDesktopRoute: @unchecked Sendable {
    private let queue: DispatchQueue
    /// 只在 `queue` 上读写（按通道号支持同一连接上的多路并发桌面流）。
    private var streamers: [UInt32: RemoteDesktopStreamer] = [:]
    private var touches: [UInt32: (sink: any RemoteNativeTouchSink, display: UInt32)] = [:]

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func add(_ streamer: RemoteDesktopStreamer) {
        queue.async { self.streamers[streamer.channel] = streamer }
    }

    func remove(channel: UInt32) {
        queue.async { self.streamers.removeValue(forKey: channel) }
    }

    /// 这一路的原生触摸交给谁（nil = 不收）。
    func setTouch(_ sink: (any RemoteNativeTouchSink)?, display: UInt32, channel: UInt32) {
        queue.async { self.touches[channel] = sink.map { ($0, display) } }
    }

    /// 兼容旧单路调用：设置唯一发送端或清空。
    func set(_ streamer: RemoteDesktopStreamer?) {
        queue.async {
            self.streamers.removeAll()
            if let streamer { self.streamers[streamer.channel] = streamer }
        }
    }

    /// 在连接队列上处理经 RDMA QP0 直达的输入事件。
    func handleRDMAInput(channel: UInt32, sequence: UInt32, payload: Data) {
        queue.async {
            self.streamers[channel]?.handleRDMAInput(sequence: sequence, payload: payload)
        }
    }

    /// 在连接队列上调用。返回 true = 这是桌面流的消息，已处理（或已按通道不符丢弃）。
    func handle(_ message: RemoteMessage) -> Bool {
        switch message.kind {
        case .desktopAck, .desktopInput, .desktopKeyframe, .desktopPaste, .desktopPasteChunk, .desktopVideoLost,
             .desktopPause, .desktopRegion, .desktopPasteFile:
            streamers[message.channel]?.handle(message)
            return true
        case .desktopTouches:
            // 帘幕的黑窗口盖着这块屏时不送：触摸能不能穿过它没验证过。
            guard let touch = touches[message.channel], !RemoteCurtain.covers(touch.display),
                  let frame = try? RemoteTouchFrame(decoding: message.payload) else { return true }
            touch.sink.send(frame, display: touch.display)
            return true
        default:
            return false
        }
    }
}

/// 编码器丢帧的诊断计数（连接队列上用）。区分「编码器把在变的画面当成没变跳过」与「画面本来就几乎没变」。
nonisolated struct RemoteEncoderDiagnostics {
    private var captured = 0
    private var identical = 0
    private var captureChanges: [Double] = []
    private var dropNormal = 0
    private var dropRefresh = 0
    private var dropKeyframe = 0
    private var dropChanges: [Double] = []
    private var sentChanges: [Double] = []

    mutating func recordCapture(change: Double?) {
        captured += 1
        guard let change else { return }
        if change == 0 { identical += 1 }
        captureChanges.append(change)
    }

    mutating func recordDrop(keyframe: Bool, refresh: Bool, change: Double?) {
        if keyframe { dropKeyframe += 1 } else if refresh { dropRefresh += 1 } else { dropNormal += 1 }
        if let change { dropChanges.append(change) }
    }

    mutating func recordSent(change: Double?) {
        if let change { sentChanges.append(change) }
    }

    /// 这一段的一行摘要并清零；什么都没发生时返回 nil。
    mutating func drain() -> String? {
        defer { self = RemoteEncoderDiagnostics() }
        guard captured > 0 || dropNormal + dropRefresh + dropKeyframe > 0 else { return nil }
        func spread(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "—" }
            let sorted = values.sorted()
            func pct(_ q: Double) -> String {
                String(format: "%.1f%%", sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] * 100)
            }
            return "p50 \(pct(0.5)) / p95 \(pct(0.95))"
        }
        return "编码器丢 普通 \(dropNormal) 刷新 \(dropRefresh) 关键帧 \(dropKeyframe)｜采集 \(captured) 帧，"
            + "与上一张完全相同 \(identical)，变化面积 \(spread(captureChanges))｜被丢的帧变化 \(spread(dropChanges))"
            + "｜发出的帧变化 \(spread(sentChanges))"
    }
}

/// 视频延迟分段（连接队列上用，随码控日志每 2 s 一行）：主流一帧从采集到手机确认，时间都花在哪。
///
/// 各段（Mac 单调时钟）：
/// - 采集交出：ScreenCaptureKit 给的采集时刻 → 帧到连接队列（含采集缩放）。
/// - 等编码：帧到连接队列 → 送进编码器（在途满、帧间隔）。这一段按「采集时刻 → 送编码」算，含上一段。
/// - 编码：送进编码器 → 编好回到连接队列。
/// - 发出到手机解码前：编好交给传输 → 确认回到 Mac，扣掉手机报的解码耗时。含发送节奏排队、链路去程、手机收齐与
///   排队、确认的回程；直连上要再分只能靠手机的钟，这里不分。
/// - 手机解码：手机确认里带的解码耗时。
/// 精修帧、解坏的帧不计（它们量的是自己多大，不是固定开销）。
nonisolated struct RemoteLatencyBreakdown {
    private struct Sent {
        var capture: UInt64
        var submitted: UInt64
        var encoded: UInt64
    }

    private var pending: [UInt32: Sent] = [:]
    private var captureDelivery: [UInt64] = []
    private var waits: [UInt64] = []
    private var encodes: [UInt64] = []
    private var transits: [UInt64] = []
    private var decodes: [UInt64] = []
    private var totals: [UInt64] = []
    private static let maxPending = 600

    mutating func recordCaptureDelivery(_ nanos: UInt64) {
        captureDelivery.append(nanos)
    }

    /// 主流一帧编好交给传输。`encodeNanos` = 送进编码器到编好。
    mutating func recordSent(sequence: UInt32, captureNanos: UInt64, encodeNanos: UInt64, now: UInt64) {
        if pending.count >= Self.maxPending, let oldest = pending.min(by: { $0.value.encoded < $1.value.encoded }) {
            pending.removeValue(forKey: oldest.key)
        }
        let submitted = now &- min(encodeNanos, now)
        pending[sequence] = Sent(capture: captureNanos, submitted: max(submitted, captureNanos), encoded: now)
    }

    mutating func recordAck(sequence: UInt32, decodeMicros: UInt32, now: UInt64) {
        guard let sent = pending.removeValue(forKey: sequence), now >= sent.encoded else { return }
        let decode = UInt64(decodeMicros) * 1000
        let transit = now - sent.encoded
        waits.append(sent.submitted &- sent.capture)
        encodes.append(sent.encoded &- sent.submitted)
        transits.append(transit > decode ? transit - decode : 0)
        decodes.append(decode)
        totals.append(now &- sent.capture)
    }

    mutating func forget(sequence: UInt32) {
        pending.removeValue(forKey: sequence)
    }

    /// 这一段的 p50 / p95（毫秒）一行并清零；这段没有确认过的主流帧时 nil。
    mutating func drain() -> String? {
        defer {
            captureDelivery = []
            waits = []
            encodes = []
            transits = []
            decodes = []
            totals = []
        }
        guard !totals.isEmpty else { return nil }
        func spread(_ values: [UInt64]) -> String {
            guard !values.isEmpty else { return "—" }
            let sorted = values.sorted()
            func pct(_ q: Double) -> Double { Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]) / 1e6 }
            return String(format: "%.0f/%.0f", pct(0.5), pct(0.95))
        }
        return "p50/p95 ms｜采集交出 \(spread(captureDelivery))｜采集→送编码 \(spread(waits))｜编码 \(spread(encodes))"
            + "｜发出→确认（扣手机解码，含节奏、链路往返、手机收齐）\(spread(transits))｜手机解码 \(spread(decodes))"
            + "｜合计 \(spread(totals))（\(totals.count) 帧）"
    }
}
