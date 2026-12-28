import CoreVideo
import Foundation

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 编码与发送

    func encode(_ sequence: UInt32, _ frame: RemoteCapturedFrame, refine: Bool) {
        guard let encoder else {
            pacer.abandon(sequence)
            return
        }
        let keyframe = encoderState.forceKeyframe
        encoderState.forceKeyframe = false
        let refresh = encoderState.forceLTRRefresh && !keyframe
        encoderState.forceLTRRefresh = false
        // 编码器的预期帧率按真正编出的主流帧率算（见 `.success`），送编前先刷新一次确保码率/丢帧回退上限立即生效。
        if !refine {
            updateEncoderFrameRate(now: DispatchTime.now().uptimeNanoseconds)
        }
        // 恢复帧被编码器丢过一次：这一帧放开到码控目标，不受「链路节奏 × linkShare」封顶，QP 上限也临时放开。
        // 恢复帧比普通帧大得多，4K 下预算被节奏压在几 Mbps、又按帧率分到每帧，QP 再被画质上限卡住时，编码器会把它
        // 整帧丢掉、再要、再丢，看的那端一直等恢复帧、普通帧全跳过（2026-11-08 mini：卡在刚连上的第一帧）。
        // 编完立刻回到封顶：多出来的只有这一帧，由发送节奏摊开。
        let boosted = (keyframe || refresh) && !refine && encoderState.recoveryDropped
        if boosted {
            if rate.bitrate > mediaBitrate { encoder.setBitrate(rate.bitrate) }
            if encoder.isLowLatency, !encoder.chroma444 { encoder.setMaxQP(RemoteQualityCap.unrestricted) }
        }
        guard let image = streamImage(frame.image, for: encoder) else {
            // 缩不出来（缓冲池用尽之类）：这一帧跳过，参考链没动。
            pacer.abandon(sequence)
            if keyframe { encoderState.forceKeyframe = true }
            if refresh { encoderState.forceLTRRefresh = true }
            pump()
            return
        }
        let encodedSize = (width: encoder.width, height: encoder.height)
        let submitted = DispatchTime.now().uptimeNanoseconds
        let captureNanos = frame.captureNanos
        let presentationNanos = nextEncoderPresentationNanos(wallNow: submitted, keyframe: keyframe,
                                                             refresh: refresh, refine: refine)
        encoder.encode(image, presentationNanos: presentationNanos, forceKeyframe: keyframe, forceLTRRefresh: refresh,
                       refine: refine) { [weak self] result in
            guard let self else { return }
            let encodeNanos = DispatchTime.now().uptimeNanoseconds &- submitted
            self.link.queue.async {
                guard !self.isStopped else { return }
                if boosted {
                    self.encoder?.setBitrate(self.mediaBitrate)
                    if self.encoder?.isLowLatency == true, self.encoder?.chroma444 != true {
                        self.encoder?.setMaxQP(self.quality.maxQP)
                    }
                }
                if keyframe || refresh, !refine {
                    if case .failure(.dropped) = result { self.encoderState.recoveryDropped = true } else { self.encoderState.recoveryDropped = false }
                }
                switch result {
                case .failure(.dropped):
                    // 码控丢帧：参考链没断，不要关键帧（关键帧更大，只会丢得更多）。但这张画面没发出去，
                    // 屏幕若就此静止，手机会停在旧画面上——没有更新的帧在等时，隔一帧时间把它再送一次。
                    self.pacer.abandon(sequence)
                    if keyframe { self.encoderState.forceKeyframe = true }
                    if refresh { self.encoderState.forceLTRRefresh = true }
                    self.stats.recordEncoderDrop()
                    if !refine {
                        self.recordQuality(bytes: nil, keyframe: keyframe)
                        self.encoderState.diagnostics.recordDrop(keyframe: keyframe, refresh: refresh, change: frame.change)
                        self.encoderState.consecutiveDrops += 1
                        if self.path.isInternet, self.video == nil, self.encoderState.consecutiveDrops >= 3 {
                            let dropNow = DispatchTime.now().uptimeNanoseconds
                            self.encoderState.dropBackoffUntilNanos = max(self.encoderState.dropBackoffUntilNanos,
                                                                    dropNow &+ 1_200_000_000)
                            self.applyRate()
                        }
                    }
                    if refine {
                        // 精修帧被丢：画面已经在手机上了，只是不够清楚。等码控缓过来再精修，别当普通帧重发。
                        self.retryRefine()
                    } else {
                        self.resendIfStill(frame, recovery: keyframe || refresh)
                    }
                    self.pump()
                case .failure:
                    self.pacer.abandon(sequence)
                    // 编码出错，参考链可能断了：下一帧必须是关键帧。
                    self.encoderState.forceKeyframe = true
                    self.pump()
                case .success(let encoded):
                    if refine {
                        self.refineState.inStreamBytes = encoded.data.count
                        self.encoderState.hasUnrefinedHighQP = false
                        self.refineState.refinedScene = true
                        self.refineState.lastRefineNanos = DispatchTime.now().uptimeNanoseconds
                    }
                    if !refine {
                        let emittedNow = DispatchTime.now().uptimeNanoseconds
                        self.encoderState.consecutiveDrops = 0
                        self.scaleState.encoderThroughput.record(submitted: submitted, finished: submitted &+ encodeNanos, change: frame.change,
                                                      scale: RemoteStreamScale(encodedWidth: encodedSize.width, of: self.width),
                                                      keyframe: encoded.isKeyframe)
                        self.encoderState.frameRateEstimate.record(now: emittedNow)
                        if self.path.isInternet, self.video == nil,
                           self.encoderState.dropBackoffUntilNanos > 0, emittedNow >= self.encoderState.dropBackoffUntilNanos {
                            self.encoderState.dropBackoffUntilNanos = 0
                            self.applyRate()
                        } else {
                            self.updateEncoderFrameRate(now: emittedNow)
                        }
                        if (encoded.averageQP ?? RemoteQualityCap.unrestricted) > Self.chroma444SharpQP {
                            self.encoderState.hasUnrefinedHighQP = true
                        } else if encoded.isKeyframe || (frame.change ?? 0) >= 0.5 {
                            self.encoderState.hasUnrefinedHighQP = false
                        }
                        self.recordQuality(bytes: encoded.data.count, keyframe: encoded.isKeyframe,
                                           averageQP: encoded.averageQP, change: frame.change)
                        self.encoderState.diagnostics.recordSent(change: frame.change)
                        if self.encoderState.droppedCapture == frame.captureNanos { self.encoderState.droppedCapture = nil }
                    }
                    var flags: RemoteDesktopFrame.Flags = []
                    if encoded.isKeyframe { flags.insert(.keyframe) }
                    if refine { flags.insert(.refine) }
                    if refresh, !encoded.isKeyframe { flags.insert(.ltrRefresh) }
                    let observedQP = encoded.averageQP ?? self.encoderState.lastObservedAverageQP
                    if !refine, (observedQP ?? 0) >= Self.lowQualityQPThreshold
                        || encodedSize.width < self.width || encodedSize.height < self.height {
                        flags.insert(.lowQuality)
                    }
                    self.send(encoded, sequence: sequence, captureNanos: captureNanos, flags: flags,
                              encodeNanos: encodeNanos, size: encodedSize, region: frame.region)
                }
            }
        }
    }

    /// 公网上一帧的时间戳最多往前走多久（见 `lastEncoderPTSNanos`）：封顶是不让编码器在停顿里攒下余额、吐出巨帧。
    ///
    /// 画面本来就慢不是停顿：6 fps 的源每隔 167 ms 才来一帧，按 45 ms 封顶，编码器刚发过大关键帧欠下的预算要多花
    /// 近一倍的时间才还清，主流接着连丢（丢包恢复后 3 s 只剩 2 fps，2026-12-17）。所以上一帧刚被码控丢掉
    ///（`overdrawn`，欠着预算、没有余额可攒）时，放宽到采集自己的间隔，最多同恢复帧一样 200 ms。
    /// 只认采集间隔、不认送编码的间隔：源有 30 fps、帧隔几百毫秒才送得出去是在途占满，那时放宽，窄中继上
    /// 一帧就能塞住 4 s。
    static func maxEncoderStepNanos(frameRate: Int, recovery: Bool, overdrawn: Bool,
                                    captureInterval: UInt64) -> UInt64 {
        let recoveryStep: UInt64 = 200_000_000
        guard !recovery else { return recoveryStep }
        let usual = max(45_000_000, 1_000_000_000 / UInt64(max(1, frameRate)) * 3 / 2)
        // 多给一成：采集回调到送编码有几毫秒抖动。
        return overdrawn ? max(usual, min(recoveryStep, captureInterval * 11 / 10)) : usual
    }

    private func nextEncoderPresentationNanos(wallNow: UInt64, keyframe: Bool, refresh: Bool, refine: Bool) -> UInt64 {
        guard encoderState.lastWallNanos > 0 else {
            encoderState.lastWallNanos = wallNow
            encoderState.lastPTSNanos = wallNow
            return wallNow
        }
        let wallDelta = max(1_000_000, wallNow &- encoderState.lastWallNanos)
        encoderState.lastWallNanos = wallNow
        let step: UInt64
        if path.isInternet {
            step = min(wallDelta, Self.maxEncoderStepNanos(frameRate: encoderState.frameRate,
                                                           recovery: keyframe || refresh || refine,
                                                           overdrawn: encoderState.consecutiveDrops > 0,
                                                           captureInterval: encoderState.captureIntervalNanos))
        } else {
            step = wallDelta
        }
        encoderState.lastPTSNanos &+= step
        return encoderState.lastPTSNanos
    }

    /// 编好的一帧发出去，计入在途。在连接队列上调用。
    func send(_ encoded: RemoteEncodedFrame, sequence: UInt32, captureNanos: UInt64,
                      flags: RemoteDesktopFrame.Flags, encodeNanos: UInt64, size: (width: Int, height: Int)? = nil,
                      region: RemoteDesktopRegion? = nil) {
        // 暂停那一刻还在编码器里的帧：编好也不发。手机不看了，恢复时反正从关键帧接上，参考链断了无所谓。
        guard !isPaused else {
            pacer.abandon(sequence)
            return
        }
        if !sentFirstFrame {
            sentFirstFrame = true
            let millis = (DispatchTime.now().uptimeNanoseconds &- createdNanos) / 1_000_000
            AppLogger.notice("远程桌面：第一帧已发出（\(flags.contains(.keyframe) ? "关键帧" : "非关键帧") "
                             + "\(encoded.data.count / 1024) KB，开流后 \(millis) ms；"
                             + "\(self.openTiming.summary) · 编码用时 \(encodeNanos / 1_000_000) ms）", category: RemoteLog.category)
        }
        let payload = RemoteDesktopFrame(flags: flags, codec: codec, sequence: sequence, captureNanos: captureNanos,
                                         width: UInt16(clamping: size?.width ?? width),
                                         height: UInt16(clamping: size?.height ?? height),
                                         parameterSets: encoded.parameterSets, data: encoded.data,
                                         ltrToken: encoded.ltrToken, region: region).encoded()
        // 单帧超过分帧上限（几乎不可能：码率上限下一帧远小于 4 MB）：不发，降码率、下一帧重来。
        guard payload.count + RemoteMessage.headerSize + 64 <= RemoteConstants.maxFrameBytes else {
            pacer.abandon(sequence)
            if !flags.contains(.sidecar) { encoderState.forceKeyframe = true }
            if rate.congestion(now: DispatchTime.now().uptimeNanoseconds) { applyRate() }
            pump()
            return
        }
        // 直连 UDP 上旁路精修走独立 KCP 队列且 3:1 让位于实时视频：只记少量字节占位防并发精修，不以 200+ KB 锁死 2 KB 实时打字回显帧。
        let trackedBytes = (flags.contains(.sidecar) && video != nil) ? min(payload.count, 16 * 1024) : payload.count
        pacer.encoded(sequence, bytes: trackedBytes)
        let sentNow = DispatchTime.now().uptimeNanoseconds
        recordSentVideoBytes(payload.count, now: sentNow)
        if flags.contains(.keyframe), !flags.contains(.refine) { encoderState.lastKeyframeBytes = payload.count }
        if !flags.contains(.refine) {
            latency.recordSent(sequence: sequence, captureNanos: captureNanos, encodeNanos: encodeNanos, now: sentNow)
        }
        if flags.contains(.refine) { refineState.sequences.insert(sequence) }
        if !flags.contains(.refine), flags.contains(.keyframe) || flags.contains(.ltrRefresh) {
            encoderState.recoverySequences.insert(sequence)
        }
        // 旁路精修帧不在参考链里，丢了也不用恢复，体积又大：走可靠通道，慢一点无所谓。
        if let video, !flags.contains(.sidecar) {
            let kind: RemoteLossPolicy.FrameKind = flags.contains(.refine) ? .normal
                : flags.contains(.keyframe) ? .keyframe : flags.contains(.ltrRefresh) ? .refresh : .normal
            video.sendVideo(payload, sequence: sequence, kind: kind)
        } else if !flags.contains(.sidecar) {
            link.sendOnQueue(RemoteMessage(.desktopFrame, channel: channel, payload: payload),
                             countsTowardBackpressure: false) { [weak self] _ in
                self?.pump()
            }
        } else {
            link.sendOnQueue(RemoteMessage(.desktopFrame, channel: channel, payload: payload),
                             countsTowardBackpressure: false)
        }
        stats.recordFrame(bytes: payload.count, encodeNanos: encodeNanos,
                          keyframe: flags.contains(.keyframe) && !flags.contains(.sidecar),
                          refine: flags.contains(.refine))
        // 这一帧已编完释放硬编槽位：若双缓冲硬编上限刚腾出空位、且网络在途上限未满，立刻把等着编的最新采集帧接力送进硬编，不等 Wi-Fi 确认回程。
        pump()
    }

    /// 编码器丢掉的画面：不马上重送。以前 16 ms 后重送同一张，编码器（低延迟码控把变化太小的帧整帧跳过）
    /// 再跳、再重送，日志里的丢帧被放大成每 2 秒上百（2026-11-08 mini：采集 11 fps 时丢 92）。画面接着在变时
    /// 下一张新画面自然会来；只有画面随后静止下来（`resendDelay` 内没有新采集帧），手机会停在更旧的画面上，
    /// 这时把它补发一次。补发的那张再被丢就算了：静止够久还有精修。
    /// `recovery`：被丢的是恢复帧。看的那端在等它、普通帧全跳过，屏幕静止时没有别的帧会把它带出来——
    /// 不能像普通帧那样重送一次就算了，每隔 `resendDelayNanos` 再来一次，直到编出来。
    func resendIfStill(_ frame: RemoteCapturedFrame, recovery: Bool = false) {
        guard recovery || encoderState.droppedCapture != frame.captureNanos else {
            encoderState.droppedCapture = nil
            return
        }
        let capture = frame.captureNanos
        encoderState.droppedCapture = capture
        // 只记时间戳，不攥着这张图：采集的表面池只有 `queueDepth` 张，多扣一张半秒，采集就可能出不了新帧。
        link.queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.resendDelayNanos))) { [weak self] in
            guard let self, !self.isStopped, self.pacer.pending == nil, self.encoderState.droppedCapture == capture,
                  let last = self.lastFrame, last.captureNanos == capture else { return }
            self.offer(last)
        }
    }

    static let resendDelayNanos: UInt64 = 500_000_000

    /// 每 2 秒一行：编码器丢的帧分类、采集帧变了多少（info 级，只在有画面时）。
    func logDiagnosticsIfDue(now: UInt64) {
        guard now &- encoderState.lastDiagnosticsLog >= 2_000_000_000 else { return }
        encoderState.lastDiagnosticsLog = now
        guard let line = encoderState.diagnostics.drain() else { return }
        AppLogger.info("桌面编码诊断：" + line, category: RemoteLog.category)
    }
}
