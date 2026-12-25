import CoreGraphics
import Foundation

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 暂停（手机在后台）

    /// 手机退到后台 / 回到前台（`desktopPause`）。
    ///
    /// 暂停只是不编不发：采集照旧（只留最新一张，恢复时有画面可编），码控、QP 上限、链路估计都不碰——对它们来说
    /// 跟屏幕静止一阵没有区别（静止时同样一帧不发），回前台不用重新爬码率。帘幕、锁屏、连接与心跳也都不受影响。
    /// 恢复一律从关键帧接上：暂停前后手机可能跳过了帧，iOS 也可能在后台收走了硬解会话。恢复本身就当关键帧请求，
    /// 手机不用再另发一条（否则同一张画面会编两遍关键帧）。
    func setPaused(_ paused: Bool) {
        if paused {
            guard !isPaused else { return }
            isPaused = true
            // 等着编的那张不编了；在途的照常等手机确认（后台的手机照收照确认，见 `RemoteDesktopReceiver.setPaused`）。
            _ = pacer.takePending()
            return
        }
        let wasPaused = isPaused
        isPaused = false
        encoderState.forceKeyframe = true
        encoderState.forceLTRRefresh = false
        rdmaState.needsFullFrame = true
        // 光标在暂停期间没发：清掉记录，下一拍按当前位置补发。
        lastCursor = nil
        guard isLive, let lastFrame else { return }
        if pacer.pending == nil {
            offer(lastFrame)
        } else {
            pump()
        }
        if wasPaused {
            // 恢复后若画面一直静止，关键帧之后照常补一次精修。
            refineState.refined = false
            refineState.retries = 0
            scheduleRefineCheck()
        }
    }

    // MARK: - 只看一个窗口时的几何

    /// 窗口挪了、改了大小，或者菜单伸出了窗口：注入与光标回报立刻按新的范围算；尺寸或占比变了才告诉主控端
    ///（光挪位置主控端不用知道）。开流成功的消息发出去之前先记着，`activate` 里补发。
    func geometryChanged(_ geometry: RemoteDesktopFrameGeometry) {
        guard !isStopped else { return }
        windowChromeState.targetBounds = geometry.bounds
        injector?.updateBounds(geometry.bounds)
        windowChromeState.pendingGeometry = geometry
        if isLive { sendGeometryIfNeeded() }
    }

    func popupsChanged(_ overlay: RemotePopupOverlay, payload: Data) {
        guard !isStopped, isLive else { return }
        injector?.updateReach(overlay.isGone ? nil : overlay.frame.offsetBy(dx: windowChromeState.targetBounds.minX, dy: windowChromeState.targetBounds.minY))
        link.sendOnQueue(RemoteMessage(.desktopPopupOverlay, channel: channel, payload: payload))
    }

    func sendGeometryIfNeeded() {
        // 换尺寸途中报来的是过渡状态的范围：不发，放开时发最终的。
        guard windowChromeState.retargetHold == nil, let geometry = windowChromeState.pendingGeometry else { return }
        windowChromeState.pendingGeometry = nil
        let previous = windowChromeState.sentGeometry ?? .whole(display.bounds)
        guard geometry.differsVisibly(from: previous) else { return }
        sendGeometry(geometry)
    }

    /// 外部事件（例如远程触发切换原生全屏）后立刻在连接队列触发一次窗口全屏态与红绿灯重查。可在任意线程调。
    func refreshWindowChromeNow() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            windowChromeState.chromeRetries = 0
            refreshWindowChrome()
        }
    }

    /// 跨屏停泊或归还移动窗口后立刻同步坐标与刷新目标进程窗口缓存（不等下一次采集帧）。可在任意线程调。
    func notifyWindowMovedExternally(bounds: CGRect?) {
        link.queue.async { [self] in
            guard !isStopped else { return }
            if let bounds {
                windowChromeState.targetBounds = bounds
                injector?.updateBounds(bounds)
            }
            injector?.invalidateWindowTargetCache()
        }
    }

    /// 同步对端独立代理窗口的获焦状态（可在任意线程调）。
    func setRemoteWindowFocused(_ focused: Bool) {
        link.queue.async { [self] in
            guard !isStopped else { return }
            injector?.setRemoteWindowFocused(focused)
        }
    }

    /// 源 Mac 出现本机物理键鼠活动时立即撤掉停泊窗口的假激活态（可在任意线程调）。
    func deactivateFakeWindowFocus() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            injector?.deactivateFakeWindowFocus()
        }
    }

    /// 源 Mac 停泊让出前台后，若远端代理窗仍获焦则补预热假激活（可在任意线程调）。
    func reprimeFakeWindowFocus() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            injector?.reprimeFakeWindowFocus()
        }
    }

    /// 发一份几何，带上视频帧此刻的像素尺寸（原地换过尺寸之后主控端要靠它知道）。
    private func sendGeometry(_ geometry: RemoteDesktopFrameGeometry, refreshesChrome: Bool = true) {
        windowChromeState.sentGeometry = geometry
        var update = geometry.update
        update.streamWidth = width
        update.streamHeight = height
        let isFullScreen = display.windowID != nil
            && (windowChromeState.knownAXFullScreen == true
                || RemoteDesktopWindows.fillsScreen(geometry.bounds, screen: CGDisplayBounds(display.id)))
        if isFullScreen {
            update.fullScreen = true
        }
        if sendsPopups, !isFullScreen, let knownButtons = windowChromeState.knownButtons, knownButtons.count == 3 {
            update.windowButtons = knownButtons.flatMap { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] }
        }
        link.sendOnQueue(RemoteMessage(.desktopGeometry, channel: channel, payload: RemoteJSON.encode(update)))
        if refreshesChrome { refreshWindowChrome() }
    }

    /// 重新读一次窗口原生全屏态与红绿灯位置，变了就补发一份几何。窗口换了大小、进出全屏时位置与状态都会变。在连接队列上。
    func refreshWindowChrome() {
        guard let windowChrome, !isStopped else { return }
        if windowChromeState.isReadingChrome {
            windowChromeState.needsChromeRefresh = true
            return
        }
        windowChromeState.isReadingChrome = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let state = windowChrome()
            guard let self else { return }
            self.link.queue.async {
                self.windowChromeState.isReadingChrome = false
                guard !self.isStopped else { return }
                let shouldRetryOnNil = self.sendsPopups ? Self.buttonRetryLimit : 4
                // 刚开流或拖拽改尺寸途中，系统窗口表与辅助功能里的窗口尺寸常有瞬时偏差，按位置对不上时返回 nil：
                // 保留已有 `knownButtons`（别清空退回左上角兜底块导致红绿灯跳动），并稍后重试以捕获取消遮挡或样式变化后的最新状态。
                guard let state else {
                    if self.windowChromeState.needsChromeRefresh {
                        self.windowChromeState.needsChromeRefresh = false
                        self.refreshWindowChrome()
                        return
                    }
                    if self.windowChromeState.chromeRetries < shouldRetryOnNil {
                        self.windowChromeState.chromeRetries += 1
                        self.link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.buttonRetryMillis)) {
                            self.refreshWindowChrome()
                        }
                    }
                    return
                }
                let previousFullScreen = self.windowChromeState.knownAXFullScreen == true
                let previousButtons = self.windowChromeState.knownButtons
                self.windowChromeState.knownAXFullScreen = state.isFullScreen
                if state.isFullScreen != true, let frames = state.buttons {
                    self.windowChromeState.knownButtons = frames
                }
                let currentFullScreen = self.windowChromeState.knownAXFullScreen == true
                let fullScreenChanged = currentFullScreen != previousFullScreen
                let buttonsChanged = self.sendsPopups && !currentFullScreen && self.windowChromeState.knownButtons != previousButtons
                if buttonsChanged, let frames = self.windowChromeState.knownButtons {
                    AppLogger.info("远程桌面：窗口红绿灯位置 \(frames.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" }.joined(separator: " "))",
                                   category: RemoteLog.category)
                }
                if fullScreenChanged {
                    AppLogger.info("远程桌面：窗口原生全屏态变为 \(currentFullScreen)", category: RemoteLog.category)
                }
                if (fullScreenChanged || buttonsChanged), self.isLive {
                    self.sendGeometry(self.windowChromeState.sentGeometry ?? .whole(self.windowChromeState.targetBounds), refreshesChrome: false)
                }
                if self.sendsPopups, state.isFullScreen != true, state.buttons == nil {
                    if self.windowChromeState.chromeRetries < Self.buttonRetryLimit {
                        self.windowChromeState.chromeRetries += 1
                        self.link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.buttonRetryMillis)) {
                            self.refreshWindowChrome()
                        }
                    }
                } else {
                    self.windowChromeState.chromeRetries = 0
                }
                if self.windowChromeState.needsChromeRefresh {
                    self.windowChromeState.needsChromeRefresh = false
                    self.refreshWindowChrome()
                }
            }
        }
    }

    // MARK: - 原地换尺寸

    /// 要原地换尺寸了（马上去改窗口大小）：从现在起到第一张新尺寸的画面出来，一张都不送、几何也不发，
    /// 主控端停在上一张画面上。可在任意线程调；之后要么调 `retarget`，要么调 `cancelRetargetHold`。
    ///
    /// 为什么要冻结（2026-11-18 user：换尺寸时画面闪）：改窗口大小到采集换成新尺寸之间有两段过渡——
    /// 1. 窗口已经变了、采集还是旧的那套：系统把新窗口等比缩进旧尺寸的画面、靠左上角放，并报来新的范围。
    ///    照发的话主控端先按「内容只占画面一角」重排一次。
    /// 2. 采集参数已经改了、新尺寸的第一帧还没出来：这时发了新的像素数，主控端拿新的排版去摆旧的画面，又跳一次。
    /// 冻结之后主控端只换一次：新的几何紧挨着新尺寸的第一帧（关键帧）发，它等那一帧到了再一起换。
    func holdForRetarget() {
        link.queue.async { [self] in
            guard !isStopped, isLive else { return }
            windowChromeState.retargetHold = .resizing
            armRetargetHoldLimit()
        }
    }

    /// 冻结最多 `retargetHoldLimitMillis`：到点还没出新尺寸的画面就放开。在连接队列上。
    private func armRetargetHoldLimit() {
        windowChromeState.retargetHoldGeneration &+= 1
        let generation = windowChromeState.retargetHoldGeneration
        link.queue.asyncAfter(deadline: .now() + .milliseconds(Self.retargetHoldLimitMillis)) { [weak self] in
            guard let self, self.windowChromeState.retargetHoldGeneration == generation, self.windowChromeState.retargetHold != nil else { return }
            AppLogger.info("远程桌面：原地换尺寸等了 \(Self.retargetHoldLimitMillis) ms 还没出新画面，先放开",
                           category: RemoteLog.category)
            self.releaseRetargetHold()
        }
    }

    /// 开流时窗口没能调成主控端要的大小（Mac 锁着屏，辅助功能改不动别的 App 的窗口，2026-11-25 真机）：
    /// 从第一帧起就一张都不送、几何也不发，直到窗口调好后 `retarget`（或放弃时 `retarget` 回原来的大小）。
    /// 主控端看到的第一帧就是调好尺寸的画面，不会先看到一张原尺寸、上下留黑边的。
    /// 要在 `start` 之前调（之后采到的帧才一张都漏不出去）；不像 `holdForRetarget` 那样到点自己放开。
    func holdUntilWindowFits() {
        link.queue.async { [self] in
            guard !isStopped else { return }
            windowChromeState.retargetHold = .awaitingFit
            windowChromeState.retargetHoldGeneration &+= 1
            lastFrame = nil
        }
    }

    /// 尺寸没换成（窗口没了、流换了）：放开冻结，画面照旧走。可在任意线程调。
    func cancelRetargetHold() {
        link.queue.async { [self] in
            guard windowChromeState.retargetHold != nil else { return }
            releaseRetargetHold()
        }
    }

    /// 放开冻结：先把最终的几何（点尺寸、视频像素数）发出去，画面随后跟上。在连接队列上。
    func releaseRetargetHold() {
        windowChromeState.retargetHold = nil
        windowChromeState.retargetHoldGeneration &+= 1
        windowChromeState.pendingGeometry = nil
        guard !isStopped else { return }
        if isLive { sendGeometry(.whole(display.bounds)) } else { windowChromeState.sentGeometry = nil }
    }

    /// 只看一个窗口时窗口改了大小：同一条流接着用，采集目标、视频尺寸、编码器换成新的，下一帧是关键帧。
    /// 比停流再开少掉重开采集（一百多毫秒）和主控端停流、开流的来回。可在任意线程调。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {
        link.queue.async { [self] in
            guard !isStopped, width > 0, height > 0 else { return }
            let resized = width != self.width || height != self.height
            self.display = display
            windowChromeState.targetBounds = display.bounds
            injector?.updateBounds(display.bounds)
            if resized {
                self.width = width
                self.height = height
                // 码率上下限按像素数定：按新尺寸重来。旁路精修的编码器按旧尺寸建的，放掉，下次精修时再建。
                let retargetRelayRTT: UInt64? = (video == nil && path.isInternet)
                    ? (link.linkFlowState?.roundTripNanos ?? rate.baselineLatency)
                    : nil
                rate = RemoteRateController(width: width, height: height, path: path, paced: video != nil,
                                            fullFrameRate: fullFrameRate, initialRTTNanos: retargetRelayRTT,
                                            now: DispatchTime.now().uptimeNanoseconds)
                pacingState.appliedRate = rate.bitrate
                stats.setBitrate(rate.bitrate)
                refineState.stillEncoderRelease?.cancel()
                refineState.stillEncoderRelease = nil
                refineState.stillEncoder = nil
                refineState.bytesByQuality = [:]
                refineState.inStreamBytes = nil
                refineState.refined = false
                refineState.refinedScene = false
                refineState.refinedChroma444 = false
                refineState.stillEncodingMajorNanos = nil
                lastMajorCaptureNanos = DispatchTime.now().uptimeNanoseconds
                encoderState.hasUnrefinedHighQP = false
                encoderState.lastObservedAverageQP = nil
                quality = RemoteQualityCap(now: DispatchTime.now().uptimeNanoseconds,
                                           floor: Self.qualityFloor(chroma444: streamChroma444))
                scaleState.pending = nil
                rebuildEncoder(scale: scaleState.selector.current, from: scaleState.selector.current, pacingRate: pacingState.linkState?.pacingRate ?? 0)
                source.retarget(display: display, width: width, height: height)
            }
            windowChromeState.pendingGeometry = nil
            if resized, let hold = windowChromeState.retargetHold {
                // 新的几何等第一张新尺寸的画面出来时紧挨着它发（`captured`），主控端一次换完。
                windowChromeState.retargetHold = .awaitingFrame
                // 从「等窗口调好」过来的没有时限，这里补上：新尺寸的画面迟迟不来也不能一直黑着。
                if hold == .awaitingFit { armRetargetHoldLimit() }
            } else {
                // 像素数没变（只挪了位置、或窗口改不动），或者没经过冻结：马上告诉主控端。
                releaseRetargetHold()
            }
            AppLogger.info("远程桌面：原地换尺寸，画面 \(width)×\(height)（窗口 \(Int(display.bounds.width))×\(Int(display.bounds.height)) 点）",
                           category: RemoteLog.category)
        }
    }

    // MARK: - 光标

    func startCursorTimer() {
        guard let cursorLocation, cursorTimer == nil else { return }
        let interval = fullFrameRate >= 90 ? Self.cursorIntervalNanos / 2 : Self.cursorIntervalNanos
        let timer = DispatchSource.makeTimerSource(queue: link.queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(interval)), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.isLive, !self.isPaused, let location = cursorLocation() else { return }
            let bounds = self.windowChromeState.targetBounds
            let point = RemoteDesktopGeometry.normalized(location, displayBounds: bounds)
            let visible = bounds.contains(location)
            let cursor = RemoteDesktopCursor(x: point.x, y: point.y, visible: visible)
            guard cursor != self.lastCursor else { return }
            self.lastCursor = cursor
            self.link.sendOnQueue(RemoteMessage(.desktopCursor, channel: self.channel, payload: cursor.encoded()))
        }
        timer.resume()
        cursorTimer = timer
    }
}

nonisolated extension RemoteDesktopStreamer {
    // MARK: - 剪贴板回传

    /// 手机第一次操作时开始看剪贴板：只查看的手机拿不到 Mac 的剪贴板。起点是此刻的版本，开流前就在剪贴板里的
    /// 东西不发。
    ///
    /// 读剪贴板全在 `clipboardQueue` 上（见它的注释）：2026-11-17 之前在连接队列上读，手机上拷的图经接力出现在
    /// Mac 的剪贴板里时，这一读卡了几十秒，手机的心跳没人回，每 4 秒判一次连接已死、重连重开流。
    func startClipboardWatch() {
        guard let clipboard, clipboardTimer == nil else { return }
        let state = clipboardState
        // 起点排在定时器第一拍之前（同一条串行队列）。
        clipboardQueue.async { [weak self] in
            state.setSeen(clipboard.changeCount)
            self?.seenDragChange = clipboard.dragChangeCount
        }
        let timer = DispatchSource.makeTimerSource(queue: clipboardQueue)
        let interval = Int(Self.clipboardIntervalNanos)
        timer.schedule(deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
                       leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.pollClipboard(clipboard) }
        timer.resume()
        clipboardTimer = timer
    }

    /// 在 `clipboardQueue` 上。
    private func pollClipboard(_ clipboard: any RemoteDesktopClipboardSource) {
        if let onShareClipboard {
            // 拖放用的是另一块剪贴板，拖起来的那一刻换版本号。
            let drag = clipboard.dragChangeCount
            if drag != seenDragChange, !isBeingWritten(clipboard.dragIsEmpty, change: drag, &emptyDrag) {
                seenDragChange = drag
                if let content = clipboard.dragged() { onShareClipboard(content, drag, .drag) }
            }
        }
        // 跨屏那一路在推：这里连看都不看，被控端的主线程正用着同一块剪贴板。停了之后从那时的版本接着看，不补报旧的。
        if isClipboardPushed() { return clipboardWasPushed = true }
        let change = clipboard.changeCount
        if clipboardWasPushed {
            clipboardWasPushed = false
            return clipboardState.setSeen(change)
        }
        guard clipboardState.isNew(change), !isBeingWritten(clipboard.isEmpty, change: change, &emptyClipboard),
              clipboardState.shouldRead(change: change) else { return }
        if let onShareClipboard {
            if let content = clipboard.share() { return onShareClipboard(content, change, .clipboard) }
            onShareClipboard(nil, change, .clipboard)
            guard clipboard.isShareable else { return }
        }
        guard let text = clipboard.text(), let content = RemoteDesktopClipboard.message(for: text) else { return }
        link.queue.async { [weak self] in
            guard let self, self.isLive else { return }
            self.link.sendOnQueue(RemoteMessage(.desktopClipboard, channel: self.channel, payload: content.encoded()))
        }
    }

    /// 换了版本号却是空的：多半是那个 App 刚清空、还没写进去（一次拷几千个文件时这段不短），写完版本号不会再变，
    /// 现在就记成看过的话这次拷贝就漏了。留两秒，还是空的才当作真的清空了。
    private func isBeingWritten(_ isEmpty: Bool, change: Int, _ since: inout (change: Int, at: ContinuousClock.Instant)?) -> Bool {
        guard isEmpty else { return false }
        if let since, since.change == change { return ContinuousClock.now - since.at < .seconds(2) }
        since = (change, .now)
        return true
    }

    /// 粘贴手机送来的内容，并且不把它当成 Mac 上的新拷贝回传：写剪贴板期间监视先停一下，写完把新的版本号记成
    /// 已经看过。在连接队列上；版本号在 `clipboardQueue` 上读。
    func pasteWithoutEcho(_ injector: any RemoteDesktopInputSink, _ paste: (any RemoteDesktopInputSink) -> Void) {
        guard let clipboard else { return paste(injector) }
        let state = clipboardState
        state.beginPaste()
        paste(injector)
        clipboardQueue.async { state.endPaste(seen: clipboard.changeCount) }
    }
}
