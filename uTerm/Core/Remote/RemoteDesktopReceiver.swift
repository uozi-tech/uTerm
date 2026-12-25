import CoreVideo
import Foundation

/// 性能 HUD 每秒记录的一个采样点。
nonisolated struct RemoteDesktopPerformanceSample: Equatable, Sendable {
    static let maxHistoryCount = 60

    var fps: Double
    var megabitsPerSecond: Double
    var latencyP50Millis: Double
    var latencyP95Millis: Double
    var hasLatency: Bool
    var transferMillis: Double
    var transferP95Millis: Double
    var networkMicros: Double?
    var isRDMA: Bool
}

/// 接收端的读数（解码队列上累加，主线程每秒取一次）。
nonisolated final class RemoteDesktopReceiverStats: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var framesPerSecond: Double = 0
        var megabitsPerSecond: Double = 0
        var decodeMillis: Double = 0
        var decodeP95Millis: Double = 0
        var decodeMaxMillis: Double = 0
        var decodeFailures = 0
        var totalFrames = 0
        /// 等到时限也没收齐的帧。
        var lostFrames = 0
        /// 等恢复帧期间跳过的帧。
        var skippedFrames = 0
        /// 呈现队列因上一帧未画完跳过的帧。
        var presentSkippedFrames = 0
        /// 最近 1 秒平均单帧实传字节（RDMA 为差分+LZ4 后实际 wire 字节；HEVC 为压缩码流字节）。
        var avgWireBytesPerFrame: Int = 0
        /// 最近 1 秒平均单帧原始未压缩字节（RDMA 为全帧 IOSurface 字节数；非 RDMA 为 0）。
        var avgRawBytesPerFrame: Int = 0
        /// 最近一帧的像素格式（`OSType`：`l10r` / `BGRA` / `420v` 等）与像素宽高。
        var pixelFormat: OSType = 0
        var pixelWidth: Int = 0
        var pixelHeight: Int = 0
        /// 是否正在走 `CAMetalLayer` 零拷贝直出（而非 `AVSampleBufferDisplayLayer`）。
        var usingMetalDirect = false
        /// `usingMetalDirect` 为 true 时，是否经线性光 Metal Lanczos-3 缩小至窗口精确物理像素（false = 1:1 点对点直出）。
        var usingMetalLanczos = false

        /// RDMA 差分 + LZ4 相比原始未压缩像素节省的比例（0...1），无原始字节统计时为 nil。
        var wireSavingsRatio: Double? {
            guard avgRawBytesPerFrame > 0, avgWireBytesPerFrame > 0,
                  avgRawBytesPerFrame > avgWireBytesPerFrame else { return nil }
            return 1.0 - Double(avgWireBytesPerFrame) / Double(avgRawBytesPerFrame)
        }

        /// RDMA 有效压缩倍率（原始字节 / 实传字节，>= 1.0），无原始字节统计时为 nil。
        var effectiveReductionMultiple: Double? {
            guard avgRawBytesPerFrame > 0, avgWireBytesPerFrame > 0 else { return nil }
            return Double(avgRawBytesPerFrame) / Double(avgWireBytesPerFrame)
        }

        /// 像素格式简短描述（性能 HUD 显示，如 `10-bit P3` / `8-bit BGRA` / `10-bit 4:4:4`）。
        var pixelFormatLabel: String? {
            switch pixelFormat {
            case 0: return nil
            case kCVPixelFormatType_ARGB2101010LEPacked: return "10-bit P3"
            case kCVPixelFormatType_32BGRA: return "8-bit BGRA"
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return "10-bit 4:2:0"
            case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: return "10-bit 4:4:4"
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return "8-bit 4:2:0"
            case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: return "8-bit 4:4:4"
            default: return nil
            }
        }
    }

    private let lock = NSLock()
    private var frames = 0
    private var bytes = 0
    private var rawBytes = 0
    private var decodeNanos: UInt64 = 0
    private var decodeSamplesNanos: [UInt64] = []
    private var failures = 0
    private var total = 0
    private var lost = 0
    private var skipped = 0
    private var presentSkipped = 0
    private var lastPixelFormat: OSType = 0
    private var lastPixelWidth = 0
    private var lastPixelHeight = 0
    private var lastAvgWireBytes = 0
    private var lastAvgRawBytes = 0
    private var metalDirect = false
    private var metalLanczos = false
    private var windowStart = DispatchTime.now().uptimeNanoseconds

    func record(bytes count: Int, decodeNanos nanos: UInt64, failed: Bool,
                rawBytes raw: Int = 0, pixelFormat: OSType = 0, width: Int = 0, height: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        frames += 1
        total += 1
        bytes += count
        rawBytes += raw
        decodeNanos += nanos
        if decodeSamplesNanos.count < 240 {
            decodeSamplesNanos.append(nanos)
        }
        if failed { failures += 1 }
        if pixelFormat != 0 { lastPixelFormat = pixelFormat }
        if width > 0 && height > 0 {
            lastPixelWidth = width
            lastPixelHeight = height
        }
    }

    func recordLost(_ count: Int) { lock.lock(); lost += count; lock.unlock() }
    func recordSkipped() { lock.lock(); skipped += 1; lock.unlock() }
    func setPresentSkipped(_ count: Int) { lock.lock(); presentSkipped = count; lock.unlock() }
    func setMetalDirect(_ direct: Bool, lanczos: Bool = false) {
        lock.lock()
        metalDirect = direct
        metalLanczos = direct && lanczos
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let seconds = max(0.001, Double(now - windowStart) / 1e9)
        var p95Millis = 0.0
        var maxMillis = 0.0
        if !decodeSamplesNanos.isEmpty {
            let sorted = decodeSamplesNanos.sorted()
            let p95Index = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
            p95Millis = Double(sorted[p95Index]) / 1e6
            maxMillis = Double(sorted[sorted.count - 1]) / 1e6
        }
        if frames > 0 {
            lastAvgWireBytes = bytes / frames
            lastAvgRawBytes = rawBytes > 0 ? rawBytes / frames : 0
        }
        let result = Snapshot(framesPerSecond: Double(frames) / seconds,
                              megabitsPerSecond: Double(bytes) * 8 / seconds / 1e6,
                              decodeMillis: frames > 0 ? Double(decodeNanos) / Double(frames) / 1e6 : 0,
                              decodeP95Millis: p95Millis,
                              decodeMaxMillis: maxMillis,
                              decodeFailures: failures, totalFrames: total, lostFrames: lost, skippedFrames: skipped,
                              presentSkippedFrames: presentSkipped,
                              avgWireBytesPerFrame: lastAvgWireBytes,
                              avgRawBytesPerFrame: lastAvgRawBytes,
                              pixelFormat: lastPixelFormat,
                              pixelWidth: lastPixelWidth,
                              pixelHeight: lastPixelHeight,
                              usingMetalDirect: metalDirect,
                              usingMetalLanczos: metalLanczos)
        frames = 0
        bytes = 0
        rawBytes = 0
        decodeNanos = 0
        decodeSamplesNanos.removeAll(keepingCapacity: true)
        windowStart = now
        return result
    }
}

/// 视频帧的接收、解码与确认，全在后台队列上。
///
/// 每收到一帧都回确认（解码失败、等关键帧跳过的也回），Mac 的在途计数靠它释放。
/// 解码失败时向 Mac 要关键帧（限频），在关键帧到来之前的 P 帧直接跳过，不往屏幕上送花屏。
/// 旁路精修帧（`.sidecar`）走另一个解码器：它不在主流的参考链里，解坏了也只是少一次精修，不要关键帧。
nonisolated final class RemoteDesktopReceiver: @unchecked Sendable {
    /// 两次关键帧请求的最短间隔：解码错一次通常连着错到下一个关键帧，不必每帧都要。
    static let keyframeRequestSpacing: UInt64 = 500_000_000

    let stats = RemoteDesktopReceiverStats()
    private let decodeQueue = DispatchQueue(label: "com.uozi.uTerm.remote.desktop.decode", qos: .userInteractive)
    private let decoder: RemoteVideoDecoder
    private let stillDecoder: RemoteVideoDecoder
    private let lock = NSLock()
    private var link: RemoteLink?
    private var channel: UInt32 = 0
    private var generation = 0
    private var lastKeyframeRequest: UInt64 = 0
    private var onImage: (@Sendable (CVPixelBuffer, RemoteDesktopFrame) -> Void)?
    /// 下一帧解出来时调一次（开流后量第一帧要多久）。
    private var onFirstImage: (@Sendable () -> Void)?
    /// 开屏时间线：第一帧上屏之前的各段记在它上面（见 `FirstImageProgress`）。
    private var firstImageTrace: RemoteConnectTrace?
    /// 只在解码队列上。
    private var firstImageProgress = FirstImageProgress()
    /// 每 2 秒一行的接收诊断（只在解码队列上）。
    private var receiveCounts = ReceiveCounts()
    private var lastReceiveLog: UInt64 = 0

    /// 收到什么、解出什么、为什么没解：看「卡在第一帧」是不是一直在等恢复帧。
    private struct ReceiveCounts {
        var keyframes = 0
        var refreshes = 0
        var normal = 0
        var sidecar = 0
        var decoded = 0
        var skippedRecovering = 0
        var failed = 0
        var lost = 0
        var nudges = 0
        var isEmpty: Bool { keyframes + refreshes + normal + sidecar + lost + nudges == 0 }
    }

    private func logReceiveIfDue(now: UInt64) {
        guard now &- lastReceiveLog >= 2_000_000_000 else { return }
        lastReceiveLog = now
        let c = receiveCounts
        receiveCounts = ReceiveCounts()
        guard !c.isEmpty else { return }
        let waiting = recovering ? String(format: "，在等恢复帧 %.1f s", Double(now &- recoveringStarted) / 1e9) : ""
        AppLogger.info("桌面接收：收到 关键帧 \(c.keyframes) 刷新 \(c.refreshes) 普通 \(c.normal) 旁路 \(c.sidecar)｜"
                       + "解出 \(c.decoded)，等恢复跳过 \(c.skippedRecovering)，解码失败 \(c.failed)，没收齐 \(c.lost)，"
                       + "催恢复 \(c.nudges)\(waiting)", category: RemoteLog.category)
    }

    /// 开流到第一帧上屏之间发生了什么：各记一次，第一帧解出来时一并报数。
    private struct FirstImageProgress {
        var sawFrame = false
        var reportedLost = false
        var reportedFailure = false
        var lost = 0
        var skipped = 0
        var failed = 0
        var stale = 0
    }
    private var onCursor: (@Sendable (RemoteDesktopCursor) -> Void)?
    /// 外部画面源送来的最近一张（`showExternalImage`）：画布晚接上时补显示，不必等画面下一次变化。
    private var externalImage: CVPixelBuffer?
    private var latestLatencyValue: RemoteDesktopLatency?
    /// App 在后台：帧照收照确认，但不解码、不渲染（见 `setPaused`）。
    private var paused = false
    /// 最近一帧是否来自雷电 RDMA 零编码直传。
    private var receivingRDMA = false

    var isReceivingRDMA: Bool {
        lock.lock(); defer { lock.unlock() }
        return receivingRDMA
    }

    /// Mac 最近报的画面往返。
    var latestLatency: RemoteDesktopLatency? {
        lock.lock(); defer { lock.unlock() }
        return latestLatencyValue
    }
    var activeVideoChannel: (any RemoteVideoDatagramChannel)? {
        lock.lock(); defer { lock.unlock() }
        return video
    }
    private var video: (any RemoteVideoDatagramChannel)?
    // 以下只在解码队列上。
    private var recentAcks: [RemoteDesktopAck] = []
    /// 参考链断了，在等恢复帧（关键帧或 LTR 刷新帧）。
    private var recovering = false
    private var recoveringSince: UInt64 = 0
    /// 这一轮从什么时候开始等恢复帧（`recoveringSince` 每催一次会重置，日志看的是这个）。
    private var recoveringStarted: UInt64 = 0
    /// 等恢复帧期间的兜底重试定时器（只在 `decodeQueue` 上）：屏幕静止或发送端在途满不再来普通帧时照样按时催发。
    private var recoveryTimer: DispatchSourceTimer?
    /// 暂停期间跳过过帧：解码器的参考链已经断了，恢复后要等关键帧。
    private var skippedWhilePaused = false
    /// 主流最近成功解出画面的序号（只在解码队列上）：直连上旁路精修走可靠 KCP、主流走不可靠数据报，
    /// 若用户已继续滚动使更新的主流帧先上屏，晚到的旧序号旁路精修只回确认不再覆盖新画面。
    private var latestDecodedMainSequence: UInt32?

    /// 等恢复帧这么久还没来，再催一次。恢复帧自己也可能丢。
    static let recoveryRetryNanos: UInt64 = 500_000_000

    init(outputPixelFormat: OSType?) {
        decoder = RemoteVideoDecoder(outputPixelFormat: outputPixelFormat)
        stillDecoder = RemoteVideoDecoder(outputPixelFormat: outputPixelFormat)
    }

    deinit {
        recoveryTimer?.cancel()
    }

    /// 渲染回调在解码队列上调用（`AVSampleBufferDisplayLayer` 可以在任意线程 enqueue）。
    func setHandlers(onImage: (@Sendable (CVPixelBuffer, RemoteDesktopFrame) -> Void)?,
                     onCursor: (@Sendable (RemoteDesktopCursor) -> Void)?) {
        lock.lock()
        self.onImage = onImage
        self.onCursor = onCursor
        let pending = externalImage
        lock.unlock()
        if let onImage, let pending { onImage(pending, Self.wholeFrame(of: pending)) }
    }

    /// App 退到后台时暂停解码，回前台恢复。
    ///
    /// 后台时屏幕上看不见画面，解码、往显示层送帧都是白耗电；iOS 还会在后台收走硬解会话，每帧解码失败 →
    /// 回「失败」确认 → Mac 每帧都补关键帧，链路上全是大帧。暂停期间每帧照常回确认（不报失败），Mac 的
    /// 在途计数与码控看到的是一条正常的流：不会因为「没确认 / 丢帧」降码率，回前台画质不用重新爬升。
    /// 恢复后第一帧前把解码器标成「参考断了」，P 帧跳过、等关键帧（调用方同时会要一个）。
    func setPaused(_ paused: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.paused = paused
    }

    /// 新开一条流之前：换代，旧流迟到的帧不再处理；解码器回到「等关键帧」。
    /// 下一次解出画面时调 `callback` 一次。
    func expectFirstImage(trace: RemoteConnectTrace? = nil, _ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        onFirstImage = callback
        firstImageTrace = trace
        lock.unlock()
        decodeQueue.async { self.firstImageProgress = FirstImageProgress() }
    }

    /// 第一帧上屏之前的事记到开屏时间线上。在解码队列上调用。
    private func noteBeforeFirstImage(_ text: String) {
        lock.lock()
        let trace = firstImageTrace
        lock.unlock()
        trace?.event(text)
    }

    private var awaitingFirstImage: Bool {
        lock.lock(); defer { lock.unlock() }
        return firstImageTrace != nil
    }

    func reset(generation: Int) {
        lock.lock()
        self.generation = generation
        link = nil
        receivingRDMA = false
        lock.unlock()
        decodeQueue.async {
            self.decoder.invalidate()
            self.stillDecoder.invalidate()
            self.recovering = false
            self.stopRecoveryTimer()
            self.latestDecodedMainSequence = nil
            self.recentAcks.removeAll(keepingCapacity: true)
        }
    }

    /// 视频从数据报通道来。要在开流之前调用：第一帧可能比开流回复先到。
    func attachVideo(_ channel: any RemoteVideoDatagramChannel, link: RemoteLink, generation: Int) {
        lock.lock()
        video = channel
        lock.unlock()
        channel.startVideoReceiving(onFrame: { [weak self] payload, desktopChannel in
            guard let self else { return }
            self.decodeQueue.async {
                self.decode(payload, channel: desktopChannel, link: link, generation: generation)
            }
        }, onLost: { [weak self] videoSequences, desktopChannel in
            guard let self else { return }
            self.decodeQueue.async {
                self.videoLost(videoSequences, channel: desktopChannel, link: link, generation: generation)
            }
        })
    }

    /// 有帧放弃了：参考链断了。告诉 Mac，之后的帧都跳过，直到恢复帧来。
    private func videoLost(_ videoSequences: [UInt32], channel: UInt32, link: RemoteLink, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        lock.unlock()
        guard current else { return }
        if awaitingFirstImage {
            firstImageProgress.lost += videoSequences.count
            if !firstImageProgress.reportedLost {
                firstImageProgress.reportedLost = true
                noteBeforeFirstImage(String(localized: "首帧前有帧没收齐、放弃（\(videoSequences.count) 帧）"))
            }
        }
        decoder.markReferenceLost()
        if !recovering {
            recovering = true
            recoveringSince = DispatchTime.now().uptimeNanoseconds
            recoveringStarted = recoveringSince
            startRecoveryTimer(channel: channel, link: link, generation: generation)
        }
        receiveCounts.lost += videoSequences.count
        logReceiveIfDue(now: DispatchTime.now().uptimeNanoseconds)
        stats.recordLost(videoSequences.count)
        link.send(RemoteMessage(.desktopVideoLost, channel: channel,
                                payload: RemoteDesktopVideoLost(videoSequences: videoSequences).encoded()))
    }

    func attach(link: RemoteLink, channel: UInt32, generation: Int) {
        lock.lock(); defer { lock.unlock() }
        guard generation == self.generation else { return }
        self.link = link
        self.channel = channel
    }

    private func startRecoveryTimer(channel: UInt32, link: RemoteLink, generation: Int) {
        stopRecoveryTimer()
        let timer = DispatchSource.makeTimerSource(queue: decodeQueue)
        let interval = Int(Self.recoveryRetryNanos)
        timer.schedule(deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, self.recovering else {
                self?.stopRecoveryTimer()
                return
            }
            self.lock.lock()
            let current = generation == self.generation
            let paused = self.paused
            self.lock.unlock()
            guard current else {
                self.stopRecoveryTimer()
                return
            }
            guard !paused else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now &- self.recoveringSince >= Self.recoveryRetryNanos else { return }
            self.receiveCounts.nudges += 1
            self.recoveringSince = now
            self.logReceiveIfDue(now: now)
            link.send(RemoteMessage(.desktopVideoLost, channel: channel,
                                    payload: RemoteDesktopVideoLost(videoSequences: []).encoded()))
        }
        recoveryTimer = timer
        timer.resume()
    }

    private func stopRecoveryTimer() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
    }

    func detach() {
        lock.lock()
        link = nil
        video?.stopVideoReceiving()
        video?.stopAudioReceiving()
        video = nil
        lock.unlock()
        decodeQueue.async {
            self.recovering = false
            self.stopRecoveryTimer()
        }
    }

    /// 连接队列上调用。`link` 是消息来的那条连接：开流的第一帧（关键帧）可能先于 `attach` 到达，
    /// 确认照样要回，所以不依赖 `attach`。
    func receive(_ message: RemoteMessage, from link: RemoteLink, generation: Int) {
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return
        }
        if self.link == nil {
            self.link = link
            channel = message.channel
        }
        lock.unlock()
        switch message.kind {
        case .desktopCursor:
            guard let cursor = try? RemoteDesktopCursor(decoding: message.payload) else { return }
            lock.lock(); let handler = onCursor; lock.unlock()
            handler?(cursor)
        case .desktopFrame:
            let payload = message.payload
            let channel = message.channel
            decodeQueue.async { self.decode(payload, channel: channel, link: link, generation: generation) }
        case .desktopLatency:
            guard let latency = try? JSONDecoder().decode(RemoteDesktopLatency.self, from: message.payload) else { return }
            lock.lock(); latestLatencyValue = latency; lock.unlock()
        default:
            break
        }
    }

    private func emitAck(_ ack: RemoteDesktopAck, channel: UInt32, link: RemoteLink,
                         videoChannel: (any RemoteVideoDatagramChannel)?) {
        recentAcks.append(ack)
        if recentAcks.count > 3 {
            recentAcks.removeFirst(recentAcks.count - 3)
        }
        // 数据报通道就绪时先经无队头阻塞的 UDP 控制快道发回执（带最近 3 帧滚动冗余），避开 Wi-Fi 上伴随 TCP 重传/延迟确认拖出的 p95 尖峰；
        // 可靠通道照旧保底发送，Mac 侧按序号幂等去重，旧版本 Mac 与连续丢包场景下在途计数同样零泄漏。
        videoChannel?.sendDesktopAcks(recentAcks, channel: channel)
        link.send(RemoteMessage(.desktopAck, channel: channel, payload: ack.encoded()))
    }

    private func decode(_ payload: Data, channel: UInt32, link: RemoteLink, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        let handler = onImage
        let paused = self.paused
        let videoChannel = video
        let viaDatagram = videoChannel != nil
        lock.unlock()
        guard current else {
            if awaitingFirstImage { firstImageProgress.stale += 1 }
            return
        }
        guard let frame = try? RemoteDesktopFrame(decoding: payload) else { return }
        if frame.flags.contains(.sidecar) {
            receiveCounts.sidecar += 1
        } else if frame.isKeyframe {
            receiveCounts.keyframes += 1
        } else if frame.flags.contains(.ltrRefresh) {
            receiveCounts.refreshes += 1
        } else {
            receiveCounts.normal += 1
        }
        logReceiveIfDue(now: DispatchTime.now().uptimeNanoseconds)
        if awaitingFirstImage, !firstImageProgress.sawFrame {
            firstImageProgress.sawFrame = true
            let kind = frame.isKeyframe ? String(localized: "关键帧")
                : frame.flags.contains(.ltrRefresh) ? String(localized: "刷新帧") : String(localized: "普通帧")
            let route = viaDatagram ? String(localized: "直连数据报") : String(localized: "可靠通道")
            noteBeforeFirstImage(String(localized: "收到首个视频帧（\(kind) \(payload.count / 1024) KB，序号 \(String(frame.sequence))，\(route)）"))
        }
        // 后台暂停：只回确认（不报失败、不带 LTR 令牌——没解过），不解码不渲染；
        // 但首帧尚未落画布前照常放行首帧，避免预热隐藏窗错过唯一静态首帧而黑屏卡住。
        let needsFirst = lock.withLock { onFirstImage != nil }
        if paused && !needsFirst {
            skippedWhilePaused = true
            emitAck(RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0),
                    channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            return
        }
        if skippedWhilePaused {
            skippedWhilePaused = false
            decoder.markReferenceLost()
        }
        let sidecar = frame.flags.contains(.sidecar)
        let start = DispatchTime.now().uptimeNanoseconds
        // 在等恢复帧：这一帧的参考没了，不能喂给解码器。确认照发，Mac 的在途计数靠它释放。
        if recovering, !sidecar, !frame.isKeyframe, !frame.flags.contains(.ltrRefresh) {
            emitAck(RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0),
                    channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            receiveCounts.skippedRecovering += 1
            if awaitingFirstImage { firstImageProgress.skipped += 1 }
            if start &- recoveringSince >= Self.recoveryRetryNanos {
                receiveCounts.nudges += 1
                recoveringSince = start
                link.send(RemoteMessage(.desktopVideoLost, channel: channel,
                                        payload: RemoteDesktopVideoLost(videoSequences: []).encoded()))
            }
            return
        }
        if sidecar, let latest = latestDecodedMainSequence, Int32(bitPattern: frame.sequence &- latest) < 0 {
            let ack = RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos, decodeMicros: 0)
            emitAck(ack, channel: channel, link: link, videoChannel: videoChannel)
            stats.recordSkipped()
            return
        }
        let image = try? (sidecar ? stillDecoder : decoder).decode(frame)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        // 先确认再渲染：确认决定 Mac 什么时候编下一帧，越早发出去链路越满。
        // 旁路帧解坏了不报失败：Mac 收到失败会给主流补关键帧，而主流没出问题。
        let ack = RemoteDesktopAck(sequence: frame.sequence, captureNanos: frame.captureNanos,
                                   decodeMicros: UInt32(min(UInt64(UInt32.max), elapsed / 1000)),
                                   failed: image == nil && !sidecar, ltrToken: image != nil ? frame.ltrToken : nil)
        if image != nil, !sidecar {
            recovering = false
            stopRecoveryTimer()
            latestDecodedMainSequence = frame.sequence
        }
        // 确认发回帧来的那条连接（伴随/直连 UDP 就绪时双路并发、先到生效）。
        emitAck(ack, channel: channel, link: link, videoChannel: videoChannel)
        stats.record(bytes: payload.count, decodeNanos: elapsed, failed: image == nil,
                     pixelFormat: image.map { CVPixelBufferGetPixelFormatType($0) } ?? 0,
                     width: image.map { CVPixelBufferGetWidth($0) } ?? 0,
                     height: image.map { CVPixelBufferGetHeight($0) } ?? 0)
        if image != nil { receiveCounts.decoded += 1 } else { receiveCounts.failed += 1 }
        if let image {
            lock.lock(); receivingRDMA = false; lock.unlock()
            handler?(image, frame)
            lock.lock()
            let first = onFirstImage
            let trace = firstImageTrace
            onFirstImage = nil
            firstImageTrace = nil
            lock.unlock()
            if let trace {
                let p = firstImageProgress
                let kind = frame.isKeyframe ? String(localized: "关键帧") : String(localized: "非关键帧")
                trace.event(String(localized: "首帧解码完（\(kind)，解码 \(String(elapsed / 1_000_000)) ms；此前没收齐 \(p.lost)、等恢复帧跳过 \(p.skipped)、解码失败 \(p.failed)、旧流丢弃 \(p.stale)）"))
            }
            first?()
        } else if !sidecar {
            if awaitingFirstImage {
                firstImageProgress.failed += 1
                if !firstImageProgress.reportedFailure {
                    firstImageProgress.reportedFailure = true
                    let kind = frame.isKeyframe ? String(localized: "关键帧") : String(localized: "非关键帧")
                    noteBeforeFirstImage(String(localized: "首帧前解码失败（\(kind)，序号 \(String(frame.sequence))）"))
                }
            }
            requestKeyframe(force: false)
        }
    }

    /// 雷电 RDMA 零编码收到一张完整的原始 `IOSurface`（已零拷贝包装为 `CVPixelBuffer`）：
    /// 不经过 `VideoToolbox` 硬解，直接送入画布渲染回调并记录传输读数。
    func receiveRawRDMA(_ image: CVPixelBuffer, metadata: RemoteRDMAFrameMetadata, generation: Int) {
        lock.lock()
        let current = generation == self.generation
        let handler = onImage
        let paused = self.paused
        let needsFirst = onFirstImage != nil
        if current && (!paused || needsFirst) { receivingRDMA = true }
        lock.unlock()
        guard current else { return }
        if paused && !needsFirst {
            stats.recordSkipped()
            return
        }
        stats.record(bytes: metadata.transferredBytes,
                     decodeNanos: UInt64(metadata.rxMicros) * 1000,
                     failed: false,
                     rawBytes: metadata.totalBytes,
                     pixelFormat: metadata.pixelFormat,
                     width: metadata.width,
                     height: metadata.height)
        // RDMA 传的是原始无损像素，标记 `.refine` 让画布免去多余的静止精修/锐化重算。
        handler?(image, Self.wholeFrame(of: image, flags: .refine))
        lock.lock()
        let first = onFirstImage
        let trace = firstImageTrace
        onFirstImage = nil
        firstImageTrace = nil
        lock.unlock()
        if let trace {
            trace.event(String(localized: "首帧经雷电 RDMA 零编码收齐（\(metadata.transferredBytes / 1024) KB，传输 \(String(metadata.rxMicros)) µs）"))
        }
        first?()
    }

    /// 向 Mac 要关键帧。`force` = 不受限频约束（回到前台这类明确的时刻）。
    func requestKeyframe(force: Bool) {
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        guard let link, force || now &- lastKeyframeRequest >= Self.keyframeRequestSpacing else {
            lock.unlock()
            return
        }
        lastKeyframeRequest = now
        let channel = self.channel
        lock.unlock()
        link.send(RemoteMessage(.desktopKeyframe, channel: channel))
    }
}

extension RemoteDesktopReceiver {
    /// 画廊：把一张图当成解好的一帧整块画面，交给画布接上的显示回调。
    func showGalleryImage(_ image: CVPixelBuffer) {
        lock.lock()
        let handler = onImage
        lock.unlock()
        handler?(image, Self.wholeFrame(of: image))
    }

    /// 一张已经解好的整块画面，在显示回调眼里是什么样的一帧。
    fileprivate nonisolated static func wholeFrame(of image: CVPixelBuffer,
                                                   flags: RemoteDesktopFrame.Flags = [.keyframe]) -> RemoteDesktopFrame {
        RemoteDesktopFrame(flags: flags, codec: .hevc, sequence: 0, captureNanos: 0,
                           width: UInt16(clamping: CVPixelBufferGetWidth(image)),
                           height: UInt16(clamping: CVPixelBufferGetHeight(image)),
                           parameterSets: [], data: Data())
    }
}

extension RemoteDesktopReceiver {
    /// 外部画面源解好的一帧：记读数，交给画布接上的显示回调。可以在任意线程调。
    nonisolated func showExternalImage(_ image: CVPixelBuffer, bytes: Int, decodeNanos: UInt64) {
        stats.record(bytes: bytes, decodeNanos: decodeNanos, failed: false)
        lock.lock()
        externalImage = image
        let handler = onImage
        lock.unlock()
        handler?(image, Self.wholeFrame(of: image))
    }

    nonisolated func forgetExternalImage() {
        lock.lock(); defer { lock.unlock() }
        externalImage = nil
    }
}
