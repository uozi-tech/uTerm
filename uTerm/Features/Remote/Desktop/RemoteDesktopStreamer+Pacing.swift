import CoreVideo
import Foundation

nonisolated extension RemoteDesktopStreamer {
    func pump() {
        guard !isPaused else { return }
        syncTransportBacklog()
        let now = DispatchTime.now().uptimeNanoseconds
        if refineState.stillEncodingMajorNanos == nil {
            while !pacer.transportBacklogged, let (sequence, frame) = pacer.next(now: now) {
                encode(sequence, frame, refine: false)
                syncTransportBacklog()
            }
        }
        let wait = pacer.waitNanos(now: now)
        if wait > 0, !flushScheduled {
            flushScheduled = true
            link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in
                guard let self else { return }
                self.flushScheduled = false
                guard !self.isStopped else { return }
                self.pump()
            }
        }
        refineIfStill(now: now)
    }

    /// 这些帧丢了：释放在途，发恢复帧。
    func framesLost(_ sequences: [UInt32], recoverEvenIfEmpty: Bool = false) {
        guard !isStopped, !sequences.isEmpty || recoverEvenIfEmpty else { return }
        for sequence in sequences {
            pacer.abandon(sequence)
            refineState.sequences.remove(sequence)
            encoderState.recoverySequences.remove(sequence)
            latency.forget(sequence: sequence)
        }
        stats.recordLostFrames(sequences.count)
        applyPendingScale()
        encoderState.awaitingRecovery = true
        if encoder?.usesLTR == true {
            encoderState.forceLTRRefresh = true
        } else {
            encoderState.forceKeyframe = true
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if rate.observeLostFrames(count: sequences.count, now: now) { applyRate() }
        // 屏幕静止时不会有新帧来触发编码：把最后一帧重编成恢复帧。
        if let lastFrame, pacer.pending == nil {
            offer(lastFrame)
        } else {
            pump()
        }
    }

    /// 在途上限：码控按往返给的，直连上再不超过链路短期发得完的量（见 `RemoteLossPolicy.inflightByteCap`）。
    /// 注意：TCP/中继的 `RemoteLinkFlow.deliveryRate` 是实发速率而非链路容量上限（屏幕静止时掉到几 KB/s），
    /// 不能拿它封顶 `pacer.maxInflightBytes`，否则空闲期在途上限缩到 0–20 KB 会锁死流水线；TCP/中继由 `RemoteLinkFlow.budget` 与 `transportBacklogged` 按真实 BDP 背压。
    func updateInflightLimits() {
        pacer.maxInflightFrames = rate.inflightFrameLimit
        var bytes = rate.inflightByteLimit
        if let linkState = pacingState.linkState {
            bytes = min(bytes, RemoteLossPolicy.inflightByteCap(pacingRate: linkState.pacingRate,
                                                               roundTripNanos: linkState.roundTripNanos))
        } else if path.isInternet {
            // 公网无数据报中继不能沿用局域网 768 KB 保底（在 1.5 Mbps 4G 上相当于 4 秒视频缓冲），
            // 但固定 96 KB 也会把 15–50 Mbps 的 5G/Wi-Fi 中继卡死在 12 fps：按真实往返与目标码率动态计算飞行窗口。
            let rttNanos = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 60_000_000
            let rttSeconds = min(0.18, max(0.05, Double(rttNanos) / 1e9))
            let window = min(0.18, max(0.08, rttSeconds + 0.04))
            let capMax = rate.bitrate >= 12_000_000 ? 384 * 1024 : (rate.bitrate >= 6_000_000 ? 192 * 1024 : 96 * 1024)
            let internetCap = max(28 * 1024, min(capMax, Int(Double(rate.bitrate) / 8.0 * window)))
            bytes = min(bytes, internetCap)
        }
        pacer.maxInflightBytes = bytes
    }

    /// 链路现状变了：调纠错强度；丢得太多就降码率。
    func linkChanged(_ state: RemoteLinkState) {
        guard !isStopped else { return }
        pacingState.linkState = state
        // 目标跟着链路封顶：不算降码率（画质上限不收紧），编码器拿的 min(目标, 视频份额) 也不变。
        if rate.capToLink(videoShare: RemoteLossPolicy.videoShare(pacingRate: state.pacingRate)) {
            pacingState.appliedRate = min(pacingState.appliedRate, rate.bitrate)
        }
        updateInflightLimits()
        updateStreamScale(state)
        let groupSize = RemoteLossPolicy.fecGroupSize(lossRate: state.lossRate, roundTripNanos: state.roundTripNanos)
        let now = DispatchTime.now().uptimeNanoseconds
        let lowered = rate.observeLoss(lossRate: state.lossRate, now: now)
        let fecChanged = groupSize != pacingState.fecGroupSize
        if fecChanged {
            pacingState.fecGroupSize = groupSize
            video?.setVideoFEC(groupSize: groupSize)
            stats.recordFEC(groupSize)
        }
        // 节奏每 200 ms 都在小幅波动，变化大了才值得动编码器。
        let drifted = abs(mediaBitrate - stats.snapshot().bitrate) * 10 >= max(1, stats.snapshot().bitrate)
        guard fecChanged || lowered || drifted else { return }
        applyRate()
    }

    /// 给编码器的码率：不超过链路实测能发的与当前编码分辨率自身的上限（降到 2/3 或 1/2 后若仍喂全尺寸的 140+ Mbps，
    /// VideoToolbox 会压到 QP 16 让硬件 CABAC 退化到 65–100 ms/帧），再扣掉纠错分片占的那部分。
    var mediaBitrate: Int {
        mediaBitrate(for: encoder.map { ($0.width, $0.height) } ?? (width, height))
    }

    func mediaBitrate(for encodedSize: (width: Int, height: Int)) -> Int {
        let sizeCap = Double(RemoteRateController.config(width: encodedSize.width, height: encodedSize.height).maxBitrate)
        var budget = min(Double(rate.bitrate), sizeCap)
        if let linkState = pacingState.linkState { budget = min(budget, RemoteLossPolicy.videoShare(pacingRate: linkState.pacingRate)) }
        return Int(budget * RemoteLossPolicy.mediaBudgetFactor(fecGroupSize: pacingState.fecGroupSize))
    }

    private func markAckSeen(_ sequence: UInt32) -> Bool {
        if pacingState.seenAckSet.contains(sequence) { return false }
        if pacingState.seenAckSet.count >= pacingState.seenAckRing.count {
            pacingState.seenAckSet.remove(pacingState.seenAckRing[pacingState.seenAckWrite])
        }
        pacingState.seenAckRing[pacingState.seenAckWrite] = sequence
        pacingState.seenAckWrite = (pacingState.seenAckWrite + 1) % pacingState.seenAckRing.count
        pacingState.seenAckSet.insert(sequence)
        return true
    }

    func acknowledged(_ ack: RemoteDesktopAck) {
        guard markAckSeen(ack.sequence) else { return }
        video?.acknowledgeVideo(sequence: ack.sequence)
        if let token = ack.ltrToken, ack.sequence >= scaleState.ltrSequenceFloor { encoder?.acknowledgeLTR(token) }
        let refine = refineState.sequences.remove(ack.sequence) != nil
        if encoderState.recoverySequences.remove(ack.sequence) != nil, !ack.failed { encoderState.awaitingRecovery = false }
        guard pacer.acknowledge(ack.sequence) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let latency = now &- ack.captureNanos
        if ack.failed {
            encoderState.forceKeyframe = true
            encoderState.awaitingRecovery = true
        }
        if refine || ack.failed {
            self.latency.forget(sequence: ack.sequence)
        } else {
            self.latency.recordAck(sequence: ack.sequence, decodeMicros: ack.decodeMicros, now: now)
        }
        let unpaced = video == nil && path.isInternet
        let hadUnpacedBackpressure = unpaced && (pacingState.unpacedBackpressuredSinceLastAck
            || link.isFlowBacklogged(on: channel, strictInternet: true))
        if hadUnpacedBackpressure, let flowRate = link.linkFlowState?.rate, flowRate > 0 {
            pacingState.activeFlowRateEMA = pacingState.activeFlowRateEMA > 0 ? pacingState.activeFlowRateEMA * 0.7 + flowRate * 0.3 : flowRate
        }
        if !refine {
            stats.recordAck(latencyNanos: latency, decodeMicros: ack.decodeMicros)
            recordMainAckJitter(latencyNanos: latency)
            let linkQueueing = pacingState.linkState.map { $0.queueDelayNanos > rate.config.queueDelayThreshold }
                ?? (path.isInternet ? unpacedLinkQueueing(latencyNanos: latency, now: now,
                                                          hadBackpressure: hadUnpacedBackpressure) : nil)
            let growthCeiling = unpaced ? unpacedInternetGrowthCeiling(now: now) : nil
            let baselineHint: UInt64? = unpaced
                ? link.linkFlowState?.roundTripNanos.flatMap { $0 >= 15_000_000 ? ($0 &+ 45_000_000) : nil }
                : nil
            let deliveredBitrate: Int? = (unpaced && pacingState.activeFlowRateEMA > 0) ? Int(pacingState.activeFlowRateEMA * 8.0) : nil
            let beforeBitrate = rate.bitrate
            if rate.observe(latencyNanos: latency, now: now, linkQueueing: linkQueueing,
                            canGrowBitrate: true, growthCeiling: growthCeiling,
                            baselineHintNanos: baselineHint,
                            deliveredBitrate: deliveredBitrate) {
                if unpaced, rate.bitrate < beforeBitrate {
                    pacingState.unpacedCeiling.recordCongestion(bitrate: rate.bitrate, now: now)
                }
                applyRate()
            }
        }
        if unpaced, !refine, !link.isFlowBacklogged(on: channel, strictInternet: true) {
            pacingState.unpacedBackpressuredSinceLastAck = false
        }
        updateInflightLimits()
        updateUnpacedStreamScale(now: now)
        applyPendingScale()
        logRateIfDue(now: now)
        pump()
    }

    private func advanceSentBuckets(to now: UInt64) {
        let slot = now / Self.sentBucketNanos
        guard slot > pacingState.sentByteSlot else { return }
        let steps = min(UInt64(Self.sentBucketCount), slot - pacingState.sentByteSlot)
        for step in 1...steps {
            pacingState.sentByteBuckets[Int((pacingState.sentByteSlot + step) % UInt64(Self.sentBucketCount))] = 0
        }
        pacingState.sentByteSlot = slot
    }

    func recordSentVideoBytes(_ bytes: Int, now: UInt64) {
        advanceSentBuckets(to: now)
        pacingState.sentByteBuckets[Int(pacingState.sentByteSlot % UInt64(Self.sentBucketCount))] &+= UInt64(max(0, bytes))
    }

    /// 最近 `buckets` 个 100 ms 桶（默认 10 桶 = 1 秒）实际发出的视频比特率（bit/s）。
    func recentSentBitrate(now: UInt64, buckets: Int = sentBucketCount) -> Double {
        advanceSentBuckets(to: now)
        let count = max(1, min(Self.sentBucketCount, buckets))
        var bytes: UInt64 = 0
        for offset in 0..<count {
            let slot = pacingState.sentByteSlot >= UInt64(offset) ? pacingState.sentByteSlot - UInt64(offset) : 0
            bytes &+= pacingState.sentByteBuckets[Int(slot % UInt64(Self.sentBucketCount))]
        }
        let windowSeconds = Double(count) * Double(Self.sentBucketNanos) / 1e9
        return Double(bytes) * 8.0 / windowSeconds
    }

    /// 只从帧耗时变短的那一步估计对称空口抖动（与 `RemoteLinkEstimator.tripDrop` 同口径）：真排队单调上涨时不会抬高抖动余量。
    private func recordMainAckJitter(latencyNanos: UInt64) {
        if let previous = pacingState.lastMainAckLatency {
            let drop = previous > latencyNanos ? Double(previous - latencyNanos) : 0
            pacingState.mainAckLatencyDrop += (drop - pacingState.mainAckLatencyDrop) / 16.0
        }
        pacingState.lastMainAckLatency = latencyNanos
        pacingState.mainAckCount += 1
    }

    /// 公网无数据报节奏路径（4G/跨网中继 TCP）的上行码率生长上限：
    /// 空载/微帧期封顶在按 RTT 分档的慢衰减拥塞天花板内（不空载膨胀回 6–7 Mbps）；
    /// 持续大面积画面变化且实发吃满目标（>= 65%）且稳定无拥塞时返回 `nil`，放开向高码率探测。
    private func unpacedInternetGrowthCeiling(now: UInt64) -> Int? {
        let rttNanos = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency
        let hasRecentMotion = now &- lastMajorCaptureNanos < 1_500_000_000
        return pacingState.unpacedCeiling.growthCeiling(currentBitrate: rate.bitrate,
                                            recentSentBitrate: recentSentBitrate(now: now),
                                            hasRecentMotion: hasRecentMotion,
                                            rttNanos: rttNanos,
                                            now: now)
    }

    /// 公网无数据报节奏路径（4G/跨网中继 TCP）上，区分「自己发满管道造成排队」与「应用受限空载下的蜂窝 eDRX/HARQ 往返抖动」。
    private func unpacedLinkQueueing(latencyNanos: UInt64, now: UInt64, hadBackpressure: Bool) -> Bool {
        let pipeBusy = hadBackpressure
            || link.hasQueuedFlowBytes(on: channel)
            || (link.linkFlowState.map { $0.inPipe * 4 >= $0.budget * 3 } ?? false)
        if !pipeBusy, min(recentSentBitrate(now: now), recentSentBitrate(now: now, buckets: 4)) < Double(rate.bitrate) * 0.35 {
            return false
        }
        if hadBackpressure, let flowRTT = link.linkFlowState?.roundTripNanos,
           latencyNanos > flowRTT &+ rate.config.queueDelayThreshold * 3 {
            return true
        }
        if pacingState.mainAckCount >= 8, let baseline = rate.baselineLatency {
            let jitterAllowance = min(150_000_000, UInt64(pacingState.mainAckLatencyDrop * 4.0))
            if latencyNanos <= baseline &+ rate.config.queueDelayThreshold &+ jitterAllowance {
                return false
            }
        }
        return true
    }

    /// 有画面在走时每 2 s 记一行：目标码率、实发帧率与码率、往返、基线、丢帧。
    func logRateIfDue(now: UInt64) {
        guard let last = pacingState.lastRateLog else {
            pacingState.lastRateLog = (now, stats.snapshot())
            return
        }
        guard now &- last.nanos >= 2_000_000_000 else { return }
        let current = stats.snapshot()
        pacingState.lastRateLog = (now, current)
        let seconds = Double(now &- last.nanos) / 1e9
        let sent = current.sent - last.stats.sent
        // 精修帧的确认不计往返（见 `refineSequences`）。
        let acked = max(0, sent - (current.refines - last.stats.refines))
        let trips = current.roundTripNanos.suffix(min(acked, current.roundTripNanos.count)).sorted()
        func percentile(_ p: Double) -> Double {
            trips.isEmpty ? 0 : Double(trips[min(trips.count - 1, Int(Double(trips.count) * p))]) / 1e6
        }
        let avgQPText = encoderState.lastObservedAverageQP.map(String.init) ?? "—"
        let chromaText = encoder?.chroma444 == true ? " 4:4:4" : (stillChroma444 ? " 4:2:0+4:4:4精修" : "")
        let encoderDropsDelta = current.encoderDrops - last.stats.encoderDrops
        let message = String(format: "桌面码控%@：目标 %.1f Mbps（编码器 %.1f）%d fps（编码器按 %d）｜采集 %.1f fps，实发 %.1f fps %.1f Mbps"
                             + "（关键帧 %d 精修 %d）｜往返 p50 %.0f p95 %.0f ms，"
                             + "基线 %.0f ms，在途上限 %d 帧 %d KB｜在途满丢 %d，码控丢 %d｜QP %@/上限 %d",
                             chromaText,
                             Double(rate.bitrate) / 1e6, Double(mediaBitrate) / 1e6, rate.frameRate, encoderState.frameRate,
                             Double(current.captured - last.stats.captured) / seconds, Double(sent) / seconds,
                             Double(current.bytes - last.stats.bytes) * 8 / seconds / 1e6,
                             current.keyframes - last.stats.keyframes, current.refines - last.stats.refines,
                             percentile(0.5), percentile(0.95), Double(rate.baselineLatency ?? 0) / 1e6,
                             pacer.maxInflightFrames, pacer.maxInflightBytes / 1024,
                             current.congestionDrops - last.stats.congestionDrops,
                             encoderDropsDelta, avgQPText, quality.maxQP)
        let link = pacingState.linkState.map { state in
            let ecn = state.ecnCERate > 0 ? String(format: " ECN %.1f%%", state.ecnCERate * 100) : ""
            return String(format: "｜链路 丢包 %.1f%%%@ 往返 %.0f ms 抖动 %.0f ms 排队 %.0f ms 节奏 %.1f Mbps%@ 纠错 %d 丢帧 %d",
                          state.lossRate * 100, ecn, Double(state.roundTripNanos ?? 0) / 1e6, Double(state.jitterNanos) / 1e6,
                          Double(state.queueDelayNanos) / 1e6, state.pacingRate * 8 / 1e6, state.shallow ? "（浅缓冲）" : "", pacingState.fecGroupSize, current.lostFrames)
        } ?? ""
        AppLogger.info(message + link, category: RemoteLog.category)
        if let breakdown = self.latency.drain() {
            AppLogger.info("桌面延迟分段：" + breakdown, category: RemoteLog.category)
        }
        if sendsLatency, !trips.isEmpty,
           let payload = try? JSONEncoder().encode(RemoteDesktopLatency(p50Millis: Int(percentile(0.5).rounded()),
                                                                        p95Millis: Int(percentile(0.95).rounded()))) {
            self.link.sendOnQueue(RemoteMessage(.desktopLatency, channel: channel, payload: payload))
        }
        // VideoToolbox 低延迟码控桶偶发在码率深跌恢复后残留赤字债（预算充裕 >= 15 Mbps 仍把过半帧当场丢成 ~10fps）：
        // 连续 2 秒丢超 30 帧且多于实发帧时原地重建会话清零码控桶，一帧之内恢复满帧。
        if encoderDropsDelta >= 30, encoderDropsDelta > max(1, sent), mediaBitrate >= 15_000_000 {
            resetWedgedEncoder(dropped: encoderDropsDelta, sent: sent)
        }
    }

    private func resetWedgedEncoder(dropped: Int, sent: Int) {
        guard let current = encoder else { return }
        guard let rebuilt = try? RemoteVideoEncoder(
            codec: codec, width: current.width, height: current.height, bitrate: mediaBitrate,
            frameRate: max(1, encoderState.frameRate), tenBit: sidecarRefine, chroma444: streamChroma444,
            ltr: video != nil) else { return }
        if rebuilt.isLowLatency, !rebuilt.chroma444 { rebuilt.setMaxQP(quality.maxQP) }
        encoder = rebuilt
        encoderState.lastWallNanos = 0
        encoderState.lastPTSNanos = 0
        encoderState.consecutiveDrops = 0
        encoderState.dropBackoffUntilNanos = 0
        scaleState.ltrSequenceFloor = pacer.nextSequence
        encoderState.forceKeyframe = true
        encoderState.forceLTRRefresh = false
        encoderState.recoveryDropped = false
        AppLogger.info("远程桌面：硬编码控桶恢复（2s 内码控丢 \(dropped) / 实发 \(sent)），已重置编码会话",
                       category: RemoteLog.category)
    }

    /// 主流的一帧编完（nil = 码控丢了）：按丢帧与预算用量调 QP 上限。
    /// 注意：`HEVC 4:4:4`（`Main44410`）下 `AppleVideoEncoder` 默认即编在 QP 16–17 且 120fps 零丢帧，
    /// 写 `MaxAllowedFrameQP` 会触发固件 10-bit QP 偏移导致大幅丢帧，因此仅在 4:2:0 低延迟流上驱动 `setMaxQP`。
    func recordQuality(bytes: Int?, keyframe: Bool, averageQP: Int? = nil, change: Double? = nil) {
        if let averageQP { encoderState.lastObservedAverageQP = averageQP }
        guard encoder?.isLowLatency == true, encoder?.chroma444 != true,
              quality.record(encodedBytes: bytes, keyframe: keyframe, averageQP: averageQP, change: change,
                             targetBitrate: mediaBitrate, frameRate: encoderState.frameRate,
                             now: DispatchTime.now().uptimeNanoseconds) else { return }
        encoder?.setMaxQP(quality.maxQP)
    }

    func isInteractiveKeyEcho(_ frame: RemoteCapturedFrame, now: UInt64) -> Bool {
        guard path.isInternet, lastKeyboardInputNanos > 0,
              now &- lastKeyboardInputNanos <= Self.interactiveKeyEchoWindowNanos else { return false }
        let change = frame.change ?? 0
        return change < 0.05
    }

    func effectiveEncoderFrameRateLimit(now: UInt64) -> Int {
        guard path.isInternet, video == nil else { return rate.frameRate }
        return RemoteUnpacedRelayCeiling.effectiveFrameRateLimit(
            bitrate: rate.bitrate,
            baseLimit: rate.frameRate,
            dropBackoffActive: encoderState.dropBackoffUntilNanos > now
        )
    }

    func applyRate() {
        let now = DispatchTime.now().uptimeNanoseconds
        if rate.bitrate < pacingState.appliedRate || rate.frameRate < rate.config.fullFrameRate,
           encoder?.isLowLatency == true, encoder?.chroma444 != true, quality.congestion() {
            encoder?.setMaxQP(quality.maxQP)
        }
        encoder?.setBitrate(mediaBitrate)
        updateEncoderFrameRate(now: now)
        let effectiveLimit = effectiveEncoderFrameRateLimit(now: now)
        var interval: UInt64 = rate.frameRate >= rate.config.fullFrameRate
            ? 0 : 1_000_000_000 / UInt64(max(1, rate.frameRate))
        // 公网中继弱网（<= 4 Mbps 或 VT 连续码控丢帧回退中）：按分档帧率同步收紧发送节拍与编码器预期帧率，
        // 避免 1.0–1.8 Mbps 仍以 30 fps 轰炸编码器把单帧预算压到 4 KB 触发漏桶透支（打字回显帧仍可经 interactiveEcho 免等）。
        if path.isInternet, video == nil, (rate.bitrate <= 4_000_000 || encoderState.dropBackoffUntilNanos > now) {
            interval = max(interval, 1_000_000_000 / UInt64(max(1, effectiveLimit)))
        }
        pacer.minimumIntervalNanos = interval
        pacingState.appliedRate = rate.bitrate
        stats.setBitrate(mediaBitrate)
    }

    /// 编码器的预期帧率 = 平滑后的送编码帧率（见 `encode`），不超过有效帧率上限；变了才写给编码器。
    func updateEncoderFrameRate(now: UInt64) {
        let frameRate = encoderState.frameRateEstimate.expected(limit: effectiveEncoderFrameRateLimit(now: now), now: now)
        guard frameRate != encoderState.frameRate else { return }
        encoderState.frameRate = frameRate
        encoder?.setFrameRate(frameRate)
    }

    func boostEncoderFrameRateForMotion(now: UInt64) {
        encoderState.frameRateEstimate.boostForMotion(limit: effectiveEncoderFrameRateLimit(now: now), now: now)
        updateEncoderFrameRate(now: now)
    }
}
