import CoreGraphics
import CoreVideo
import Foundation

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 窄链路降分辨率

    /// 链路现状变了：按每像素每帧分到的比特数选尺寸档，换了档就按新尺寸重建主编码器。局域网、中继（没有
    /// 发送节奏）不动。
    func updateStreamScale(_ state: RemoteLinkState) {
        guard video != nil, path.isInternet else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let byLink = RemoteStreamScalePolicy.wanted(
            videoShare: RemoteLossPolicy.videoShare(pacingRate: state.pacingRate), limited: state.limited,
            width: width, height: height, current: scaleState.selector.current)
        let wanted = min(RemoteStreamScalePolicy.gated(byLink, current: scaleState.selector.current, starved: mainStreamStarved(now: now)),
                         scaleByEncoder(now: now))
        let previous = scaleState.pending?.from ?? scaleState.selector.current
        if scaleState.selector.update(wanted, now: now) {
            scaleState.pending = (scaleState.selector.current, previous)
        } else if let pending = scaleState.pending, pending.scale < pending.from, wanted >= pending.from {
            // 排在途期间链路已涨上来、不再需要降档：撤掉还没来得及执行的旧降档请求，不白白重建编码器。
            scaleState.selector = RemoteStreamScaleSelector(current: pending.from)
            scaleState.pending = nil
        }
        applyPendingScale()
    }

    /// 公网中继 TCP（`video == nil && path.isInternet`）在发生过拥塞降码率且满屏运动真正挨饿时，才允许降主流分辨率保帧率与抗块效应；
    /// 严禁在开流冷启动或 `0.0–0.2%` 静止画面上因微帧跳过而误降档，且在长时间静止无拥塞时允许平滑阶梯升回清晰档位。
    func updateUnpacedStreamScale(now: UInt64) {
        guard video == nil, path.isInternet else { return }
        let rtt = link.linkFlowState?.roundTripNanos ?? rate.baselineLatency ?? 0
        var byRate = RemoteStreamScalePolicy.wanted(
            videoShare: Double(rate.bitrate), limited: rate.hasCongested,
            width: width, height: height, current: scaleState.selector.current)
        // 4G 空载天花板（3.0 / 2.5 Mbps）低于 2852×1604 的升档门槛（3.09 / 8.23 Mbps），
        // 画面静止且持续无拥塞时允许按 RemoteStreamScaleSelector 的 5 秒节拍一档一档恢复清晰度。
        if scaleState.selector.current < .full,
           now &- lastMajorCaptureNanos >= 6_000_000_000,
           pacingState.unpacedCeiling.isCalmForScaleRecovery(now: now, currentBitrate: rate.bitrate, rttNanos: rtt) {
            byRate = .full
        }
        let minWindow: UInt64 = (rate.hasCongested && rtt >= 90_000_000) ? 1_000_000_000 : RemoteStreamScalePolicy.starvationMinimumNanos
        let hasSubstantialMotion = lastSubstantialMotionNanos > 0
            && now &- lastSubstantialMotionNanos <= 1_500_000_000
        let starved = hasSubstantialMotion && mainStreamStarved(now: now, minimumNanos: minWindow)
        let wanted = min(RemoteStreamScalePolicy.gated(byRate, current: scaleState.selector.current, starved: starved),
                         scaleByEncoder(now: now))
        let previous = scaleState.pending?.from ?? scaleState.selector.current
        if scaleState.selector.update(wanted, now: now) { scaleState.pending = (scaleState.selector.current, previous) }
    }

    /// 编码器跟得上的最大一档。公网上链路和编码器谁更窄听谁的。
    private func scaleByEncoder(now: UInt64) -> RemoteStreamScale {
        scaleState.encoderThroughput.wanted(
            frameRateLimit: effectiveEncoderFrameRateLimit(now: now),
            target: path.isInternet ? RemoteEncoderThroughput.internetTargetFrameRate : RemoteEncoderThroughput.targetFrameRate)
    }

    /// 内网（含没有雷电时的 Wi-Fi）：带宽够、编码器跟不上时降一档保 60 fps。画面停下来旁路精修补全尺寸，
    /// 停够 `RemoteStreamScaleSelector.upgradeHoldNanos` 主流也升回去。
    func updateLocalStreamScale(_ frame: RemoteCapturedFrame, now: UInt64) {
        scaleState.encoderThroughput.noteCapture(now: now, change: frame.change)
        // 公网上由链路状态（直连）或确认（中继）那边一起定档。
        guard !path.isInternet else { return }
        let wanted = scaleByEncoder(now: now)
        let previous = scaleState.pending?.from ?? scaleState.selector.current
        if scaleState.selector.update(wanted, now: now) {
            scaleState.pending = (scaleState.selector.current, previous)
            if let nanos = scaleState.encoderThroughput.fullSizeNanos {
                let chosen = Self.label(scaleState.selector.current)
                AppLogger.info(String(format: "远程桌面：编码器全尺寸一帧约 %.0f ms，改按%@编", nanos / 1e6, chosen),
                               category: RemoteLog.category)
            }
        }
        applyPendingScale()
    }

    /// 选好的档等在途回到链路容得下的量再换：换尺寸的关键帧排在一堆没发完的旧帧后面，只会让看的那端干等（带宽
    /// 骤降那一刻在途还积着骤降前的约 768 KB，1 Mbps 上要发 6 秒，2026-11-09 A/B 满屏最长卡顿 7 s）。在途上限
    /// 按链路节奏算（见 `updateInflightLimits`），骤降后马上缩到零点几秒的量；超出的旧帧到点会被放弃，等不了太久。
    /// 挨着上限的稳态窄链路（3G）不用等。确认、丢帧、链路状态变化时都来看一眼。
    func applyPendingScale() {
        guard let pending = scaleState.pending, pacer.inflightBytes <= pacer.maxInflightBytes else { return }
        scaleState.pending = nil
        let effectivePacing = pacingState.linkState?.pacingRate ?? (Double(rate.bitrate) / 8.0)
        rebuildEncoder(scale: pending.scale, from: pending.from, pacingRate: effectivePacing)
    }

    /// 记一份采集 / 送出帧数，看最近 `starvationWindowNanos` 里主流是不是在挨饿。精修帧不算送出。
    private func mainStreamStarved(now: UInt64,
                                   minimumNanos: UInt64 = RemoteStreamScalePolicy.starvationMinimumNanos) -> Bool {
        let snapshot = stats.snapshot()
        scaleState.frameCountSamples.append((now, snapshot.captured, snapshot.sent - snapshot.refines))
        scaleState.frameCountSamples.removeAll { now &- $0.nanos > RemoteStreamScalePolicy.starvationWindowNanos }
        guard let oldest = scaleState.frameCountSamples.first, let newest = scaleState.frameCountSamples.last else { return false }
        return RemoteStreamScalePolicy.starved(captured: newest.captured - oldest.captured,
                                               sent: newest.sent - oldest.sent,
                                               seconds: Double(newest.nanos &- oldest.nanos) / 1e9,
                                               minimumNanos: minimumNanos)
    }

    /// 按新尺寸重建主编码器（VideoToolbox 的会话改不了尺寸），下一帧是关键帧。手机每个关键帧按参数集重建解码
    /// 会话、显示层按 Mac 屏幕的点尺寸拉伸，坐标也按屏幕归一化，新老手机都不用知道尺寸换了。建不了就留着旧的。
    func rebuildEncoder(scale: RemoteStreamScale, from previous: RemoteStreamScale, pacingRate: Double) {
        let size = scale.size(width: width, height: height)
        guard encoder?.width != size.width || encoder?.height != size.height else { return }
        let rebuilt: RemoteVideoEncoder
        do {
            rebuilt = try RemoteVideoEncoder(codec: codec, width: size.width, height: size.height,
                                             bitrate: mediaBitrate(for: size),
                                             frameRate: max(1, encoderState.frameRate), tenBit: sidecarRefine, chroma444: streamChroma444,
                                             ltr: video != nil)
        } catch {
            AppLogger.info("远程桌面：按 \(size.width)×\(size.height) 重建编码器失败（\(error)），照旧", category: RemoteLog.category)
            return
        }
        if rebuilt.isLowLatency, !rebuilt.chroma444 { rebuilt.setMaxQP(quality.maxQP) }
        encoder = rebuilt
        scaleState.encoderThroughput.resetForRebuild()
        encoderState.lastWallNanos = 0
        encoderState.lastPTSNanos = 0
        encoderState.consecutiveDrops = 0
        encoderState.dropBackoffUntilNanos = 0
        scaleState.ltrSequenceFloor = pacer.nextSequence
        encoderState.forceKeyframe = true
        encoderState.forceLTRRefresh = false
        encoderState.recoveryDropped = false
        AppLogger.info(String(format: "远程桌面：链路 %.2f Mbps，画面 %@ → %@，按 %d×%d 编码",
                              pacingRate * 8 / 1e6, Self.label(previous), Self.label(scale), size.width, size.height),
                       category: RemoteLog.category)
    }

    static func label(_ scale: RemoteStreamScale) -> String {
        switch scale {
        case .full: "全尺寸"
        case .twoThirds: "2/3"
        case .half: "1/2"
        }
    }

    /// 送进 `encoder` 的那张：尺寸对得上就是原图，否则缩到编码尺寸（采集尺寸不变）。缩不出来返回 nil。
    func streamImage(_ image: CVPixelBuffer, for encoder: RemoteVideoEncoder) -> CVPixelBuffer? {
        guard CVPixelBufferGetWidth(image) != encoder.width || CVPixelBufferGetHeight(image) != encoder.height else {
            return image
        }
        let format = CVPixelBufferGetPixelFormatType(image)
        if scaleState.scaler?.width != encoder.width || scaleState.scaler?.height != encoder.height || scaleState.scalerFormat != format {
            scaleState.scaler = RemoteFastFrameScaler(width: encoder.width, height: encoder.height, outputFormat: format)
            scaleState.scalerFormat = format
        }
        return scaleState.scaler?.scale(image)
    }
}
