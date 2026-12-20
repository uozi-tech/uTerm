import CoreVideo
import Foundation

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 静止精修

    /// 精修帧被码控丢掉后重试的次数（每段静止重新计）。

    func retryRefine() {
        guard refineState.retries < 10 else { return }
        refineState.retries += 1
        refineState.refined = false
        link.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    func scheduleRefineCheck(after delayNanos: UInt64? = nil) {
        let wait = delayNanos ?? Self.refineDelayNanos
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    func scheduleMicroStillRefineCheck() {
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.microStillRefineDelayNanos))) { [weak self] in
            guard let self, !self.isStopped else { return }
            self.refineIfStill(now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// 这次精修用哪档画质：链路一秒内发得完的最高一档；哪档都发不完时 nil（不精修）。窄链路上不能放一张发好几秒
    /// 的精修：它走可靠通道，占着在途名额和链路，主流一帧都发不出去（2026-11-09 3G 直连打字卡 8 s；同日一张估成
    /// 61 KB、实际约 145 KB 的旁路精修在 3G 上卡了 2.9 s）。按精修自己的大小估：这档编过就用实测，没编过按主流
    /// 关键帧折算（`refineSizeFactor`）。旁路精修发不完时降一档画质换一张发得完的，静止后照样能补清楚。
    /// 局域网照旧最高档；公网中继按 `max(目标速率, 实测送达速率)` 选档（既不在 1–2 Mbps 中继上硬塞 500 KB 巨帧，也不在空载时误杀精修）。
    private var refineQuality: Double? {
        let top = Self.stillQualities[0]
        let budget: Double
        if let linkState = pacingState.linkState {
            if path.isInternet {
                // 公网直连旁路精修走 KCP，开流尚未撞顶时 pacingRate 停在 8 Mbps 起步值，
                // 若按 1.0 s（1 MB）放行，4G 弱网上会塞进 500 KB 巨帧堵塞 KCP 打字与视频 2–4 秒；
                // 收紧到 0.50 s（未探顶时 0.30 s 且封顶 220 KB），既保清又不堵回显。
                let raw = linkState.pacingRate * (linkState.limited ? 0.50 : 0.30)
                budget = linkState.limited ? raw : min(raw, 220_000)
            } else {
                budget = linkState.pacingRate * Self.refineLinkSeconds
            }
        } else if path.isInternet {
            // 公网中继与主流及按键共用同一条 TCP 通道：常规公网按 0.35 s 预算（6 Mbps 约 262 KB，覆盖 0.3 档清晰精修），
            // 在实测拥塞或窄带宽（< 4 Mbps）时结合实测送达速率收紧到 0.28 s，避免停顿瞬间灌入 300+ KB 巨帧阻塞续打。
            let rateBytes = Double(rate.bitrate) / 8.0
            let effectiveBytes = (pacingState.activeFlowRateEMA > 0 && rate.hasCongested)
                ? min(rateBytes, pacingState.activeFlowRateEMA) : rateBytes
            let factor = (rate.hasCongested || rate.bitrate < 4_000_000) ? 0.28 : 0.35
            budget = effectiveBytes * factor
        } else {
            return top
        }
        guard budget > 0 else { return top }
        guard sidecarRefine else {
            // 主流里精修跟一个主流关键帧差不多大。
            return Double(refineState.inStreamBytes ?? encoderState.lastKeyframeBytes) <= budget ? top : nil
        }
        return Self.stillQualities.first { Double(estimatedRefineBytes(quality: $0)) <= budget }
    }

    /// 一张旁路精修大约多大：这档编过就用上次的；别的档编过就按画质折算；都没编过按主流关键帧折算；
    /// 什么都还没有（0）时不拦。
    private func estimatedRefineBytes(quality: Double) -> Int {
        if let measured = refineState.bytesByQuality[quality] { return measured }
        if let (known, bytes) = refineState.bytesByQuality.first {
            return Int(Double(bytes) * Self.refineSizeFactor(quality) / Self.refineSizeFactor(known))
        }
        return Int(Double(encoderState.lastKeyframeBytes) * Self.refineSizeFactor(quality))
    }

    static let refineLinkSeconds = 1.0
    /// 旁路精修的画质档，从高到低（最高档即 `RemoteVideoEncoder.stillQuality`）。
    static let stillQualities: [Double] = [RemoteVideoEncoder.stillQuality, 0.5, 0.3]

    /// 各档旁路精修大约是一个主流关键帧的几倍。旁路编码器按画质编、不看码率，最高档比主流关键帧大一倍多
    /// （1856×1206 实测：主流关键帧 233 / 264 KB，0.75 档 501 / 561 KB，0.5 档 296 / 338 KB，0.3 档 139 / 155 KB；
    /// 打字画面 / 满屏细节）。只在这档没编过时粗估用，编过就按实测。
    static func refineSizeFactor(_ quality: Double) -> Double {
        switch quality {
        case 0.6...: return 2.2
        case 0.4..<0.6: return 1.3
        default: return 0.6
        }
    }

    /// 画面静止够久、链路空闲、还没精修过：把最后一帧用更高的画质重编一次。
    /// 此外，若主流曾因滚动出现高 QP 模糊或降过编码分辨率，即使屏幕仍有 `< 0.5%` 的光标/状态栏微帧在跳，
    /// 只要大面积运动已停止满 `microStillRefineDelayNanos`（500 ms），也允许补发一张旁路精修恢复全屏清晰文字。
    func refineIfStill(now: UInt64) {
        // 最近一帧经 RDMA 无损送达：不用精修。走了 HEVC 的（超出 MR 上限、按区域取的帧）照常精修。
        if rdmaState.lastFrameViaRDMA, rdmaSender?.isActive == true { return }
        let bitrateAllowsRefine = sidecarRefine
            ? (rate.bitrate > rate.config.minBitrate || !rate.hasCongested)
            : (rate.bitrate >= Self.refineMinBitrate)
        guard isLive, !isPaused, windowChromeState.retargetHold == nil, !refineState.refined, !refineState.fetchInFlight, !encoderState.awaitingRecovery,
              bitrateAllowsRefine, let lastFrame, let quality = refineQuality else { return }
        if path.isInternet, lastKeyboardInputNanos > 0 {
            let sinceTyping = now &- lastKeyboardInputNanos
            if sinceTyping < Self.internetTypingRefineHoldNanos {
                // 公网打字活跃期延后精修，等用户停打满 1.5 s 后再补清，消除打字间隙 269–332 ms 编码前等待。
                scheduleRefineCheck(after: Self.internetTypingRefineHoldNanos - sinceTyping + 50_000_000)
                return
            }
        }
        if path.isInternet {
            // 公网：上一次大变化之后至少等 `internetRefineDelayNanos`；只有光标闪烁这类微帧时，离上次精修至少隔
            // `microStillRefineCooldownNanos`，免得每闪一下就补一张精修帧占着 4G 管道。没到点就约好到点再看：
            // 之后可能再也没有新帧来触发。
            let sinceMajor = now &- lastMajorCaptureNanos
            if sinceMajor < Self.internetRefineDelayNanos {
                scheduleRefineCheck(after: Self.internetRefineDelayNanos - sinceMajor + 20_000_000)
                return
            }
            let sinceRefine = now &- refineState.lastRefineNanos
            if refineState.lastRefineNanos > lastMajorCaptureNanos, sinceRefine < Self.microStillRefineCooldownNanos {
                scheduleRefineCheck(after: Self.microStillRefineCooldownNanos - sinceRefine + 20_000_000)
                return
            }
        }
        let fullStill = pacer.pending == nil && pacer.inflight.isEmpty && !pacer.transportBacklogged
            && now &- lastCaptureNanos >= Self.refineDelayNanos
        let needs444Upgrade = stillChroma444 && !refineState.refinedChroma444
        let needsPostMotionRefine = encoderState.hasUnrefinedHighQP || scaleState.selector.current != .full || needs444Upgrade
        let microStill = !fullStill && sidecarRefine && needsPostMotionRefine && refineState.stillEncodingMajorNanos == nil
            && !pacer.transportBacklogged && pacer.inflight.count <= 3 && pacer.inflightBytes <= 24 * 1024
            && now &- lastMajorCaptureNanos >= Self.microStillRefineDelayNanos
            && now &- refineState.lastRefineNanos >= Self.microStillRefineCooldownNanos
        guard fullStill || microStill else { return }
        let suppressPassive444Rescale = stillChroma444 && refineState.refinedChroma444 && !encoderState.hasUnrefinedHighQP && scaleState.selector.current == .full
        if suppressPassive444Rescale {
            commitRefine(baseFrame: lastFrame, rescaled: nil, quality: quality, microStill: microStill, now: now)
            return
        }
        let baseFrame = lastFrame
        let majorAtStart = lastMajorCaptureNanos
        let allowMicro = microStill
        refineState.fetchInFlight = true
        source.fetchRefinedImage(of: baseFrame.image) { [weak self] rescaled in
            guard let self else { return }
            // 这张图交过来之后采集那一头不再碰它，换到连接队列上只有这里用。
            nonisolated(unsafe) let rescaled = rescaled
            self.link.queue.async {
                self.refineState.fetchInFlight = false
                guard !self.isStopped, self.isLive, !self.isPaused, self.windowChromeState.retargetHold == nil,
                      !self.refineState.refined, !self.encoderState.awaitingRecovery else { return }
                let frameUnchanged = self.lastFrame?.captureNanos == baseFrame.captureNanos
                    || (allowMicro && self.lastMajorCaptureNanos == majorAtStart)
                guard frameUnchanged, let currentLast = self.lastFrame else { return }
                self.commitRefine(baseFrame: currentLast, rescaled: rescaled, quality: quality,
                                  microStill: allowMicro, now: DispatchTime.now().uptimeNanoseconds)
            }
        }
    }

    private func commitRefine(baseFrame: RemoteCapturedFrame, rescaled: CVPixelBuffer?, quality: Double,
                              microStill: Bool, now: UInt64) {
        let sharp444 = encoder?.chroma444 == true && (encoderState.lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= Self.chroma444SharpQP
        let sharp420AfterRefine = refineState.refinedScene
            && (encoderState.lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= RemoteQualityCap.floor
        // 公网打字活跃间隙（4 秒内敲过键盘）且当前主流画质已经清晰（常规 ≤ floor，4G 高 RTT 中继 ≤ 30）：
        // 跳过冗余的 140–300 KB 旁路关键帧，避免在 4G 弱网停顿 1.5 s 瞬间塞进大帧引发 1.3 s 打字回显尖峰。
        let highRTTRelay = video == nil && path.isInternet
            && (link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 0) >= 90_000_000
        let typingQPFloor = highRTTRelay ? 30 : RemoteQualityCap.floor
        let sharpDuringInternetTyping = path.isInternet && !stillChroma444 && lastKeyboardInputNanos > 0
            && now &- lastKeyboardInputNanos < 4_000_000_000
            && (encoderState.lastObservedAverageQP ?? RemoteQualityCap.unrestricted) <= typingQPFloor
        if rescaled == nil, (!encoderState.hasUnrefinedHighQP || sharpDuringInternetTyping),
           (scaleState.selector.current == .full || (refineState.refinedScene && now &- refineState.lastRefineNanos < 8_000_000_000)),
           sharp444 || sharp420AfterRefine || sharpDuringInternetTyping {
            // 主流已达高画质地板（4:4:4，或当前整屏场景已精修过且 4:2:0 主流稳定在低 QP 仅剩光标微闪）：省掉每秒重发整屏旁路关键帧。
            refineState.refined = true
            return
        }
        guard let (sequence, frame) = pacer.submitDirect(baseFrame, now: now) else { return }
        refineState.refined = true
        // 采集要再缩一截时运动帧用的是快缩法，或 1:1 零拷贝 x420 主流在静止时单拍了一张无损 xf44：
        // 精修换成高画质全色度源图（采集时刻保持一致，供 `encodeStill` 校验期间画面是否变动）。
        let still = rescaled
            .map { RemoteCapturedFrame(image: $0, captureNanos: frame.captureNanos, change: frame.change,
                                       region: RemoteFrameRegionTag.region(of: $0)) } ?? frame
        if sidecarRefine {
            encodeStill(sequence, still, quality: quality, allowMicroDrift: microStill)
        } else {
            encode(sequence, still, refine: true)
        }
    }

    /// 旁路精修：另一个会话把这张静止画面编成高画质关键帧。编好时画面若已经变了（手机上已是更新的
    /// 主流画面），就不发：发了会把旧画面盖回去。
    private func encodeStill(_ sequence: UInt32, _ frame: RemoteCapturedFrame, quality: Double,
                             allowMicroDrift: Bool = false) {
        guard let stillEnc = stillEncoderForUse() else {
            pacer.abandon(sequence)
            return
        }
        let majorAtStart = lastMajorCaptureNanos
        if allowMicroDrift { refineState.stillEncodingMajorNanos = majorAtStart }
        stillEnc.setStillQuality(quality)
        let submitted = DispatchTime.now().uptimeNanoseconds
        stillEnc.encode(frame.image, presentationNanos: submitted, forceKeyframe: true, refine: false) { [weak self] result in
            guard let self else { return }
            let encodeNanos = DispatchTime.now().uptimeNanoseconds &- submitted
            self.link.queue.async {
                guard !self.isStopped else { return }
                if allowMicroDrift, self.refineState.stillEncodingMajorNanos == majorAtStart {
                    self.refineState.stillEncodingMajorNanos = nil
                }
                let frameUnchanged = self.lastFrame?.captureNanos == frame.captureNanos
                    || (allowMicroDrift && self.lastMajorCaptureNanos == majorAtStart)
                guard case .success(let encoded) = result, encoded.isKeyframe, frameUnchanged else {
                    self.pacer.abandon(sequence)
                    self.pump()
                    return
                }
                self.refineState.bytesByQuality[quality] = encoded.data.count
                self.encoderState.hasUnrefinedHighQP = false
                self.refineState.refinedScene = true
                if stillEnc.chroma444 { self.refineState.refinedChroma444 = true }
                self.refineState.lastRefineNanos = DispatchTime.now().uptimeNanoseconds
                self.send(encoded, sequence: sequence, captureNanos: frame.captureNanos,
                          flags: [.keyframe, .refine, .sidecar], encodeNanos: encodeNanos, region: frame.region)
            }
        }
    }

    /// 旁路精修的编码器多久没用就放掉。精修只在画面静止时来一次，一直开着的话这块会话（5K 下几十 MB 的
    /// 表面与参考数据）大部分时间白占着（2026-11-09 mini：uTerm + VTEncoderXPCService 合计约 1 GB）。
    static let stillEncoderIdleNanos: UInt64 = 30_000_000_000

    /// 要精修了：没有编码器就现建一个（建不了就不精修），并把「闲久了放掉」往后推。
    func stillEncoderForUse() -> RemoteVideoEncoder? {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard sidecarRefine, !isStopped else { return nil }
        if refineState.stillEncoder == nil {
            refineState.stillEncoder = try? RemoteVideoEncoder(codec: codec, width: width, height: height, bitrate: 0,
                                                   frameRate: rate.frameRate, tenBit: true, chroma444: chroma444,
                                                   purpose: .still)
        }
        refineState.stillEncoderRelease?.cancel()
        let release = DispatchWorkItem { [weak self] in
            self?.refineState.stillEncoder = nil
            self?.refineState.stillEncoderRelease = nil
        }
        refineState.stillEncoderRelease = release
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.stillEncoderIdleNanos)), execute: release)
        return refineState.stillEncoder
    }
}
