import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

// MARK: - 窗口几何、区域与调速

nonisolated extension ScreenCaptureFrameSource {
    /// 窗口改了大小：同一条采集流接着用，只把目标和输出尺寸换掉（`SCStream.updateConfiguration`），不重开。
    /// 重开一条流到出第一帧要一百多毫秒；改配置是异步的，改完前到的帧还是旧尺寸，推流器先缩着用。
    func retarget(display: RemoteDesktopDisplay, width: Int, height: Int) {
        queue.async { [self] in
            self.display = display
            self.width = width
            self.height = height
            guard let configuration else { return }
            let bundle = makeScalers(displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
                                     width: width, height: height)
            let scaler = bundle.scaler
            let useRawRDMA = preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height)
            configuration.width = scaler != nil ? bundle.capture.width : width
            configuration.height = scaler != nil ? bundle.capture.height : height
            configuration.pixelFormat = scaler != nil ? kCVPixelFormatType_32BGRA : bundle.outputFormat
            configuration.minimumFrameInterval = useRawRDMA ? .zero : CMTime(value: 1, timescale: CMTimeScale(frameRate))
            configuration.queueDepth = useRawRDMA ? 6 : Self.recommendedQueueDepth(frameRate: frameRate, hasScaler: scaler != nil)
            governor = Self.makeGovernor(frameRate: frameRate)
            self.scaler = scaler
            self.metalScaler = bundle.metalScaler
            self.fastScaler = bundle.fastScaler
            if CGSize(width: configuration.width, height: configuration.height) != captureFrameSize {
                awaitedCaptureSize = (configuration.width, configuration.height, DispatchTime.now().uptimeNanoseconds)
            }
            captureFrameSize = CGSize(width: configuration.width, height: configuration.height)
            baseCaptureSize = (configuration.width, configuration.height)
            // 按旧尺寸留着的东西都作废：比对用的上一张、按区域重出用的那张、几何（下一帧重新报）。
            region = nil
            lastCapture = nil
            previousCapture = nil
            previousSurfaceSeed = nil
            lastGeometry = nil
            cachedUnionLookup = nil
            windowLayout = nil
            lock.lock()
            refineScaler = scaler
            stillRefineMetalScaler = bundle.stillMetalScaler
            stillRefineFastScaler = bundle.stillFastScaler
            stillRefineFallbackScaler = bundle.stillFallbackScaler
            lastScaled = nil
            lastRaw = nil
            lastRegion = nil
            lastCrop = nil
            currentContentFraction = CGSize(width: 1, height: 1)
            let stream = self.stream
            lock.unlock()
            guard let stream else { return }
            if ownFullScreen != nil {
                // 采的是 App 的整屏，范围没变，只换像素尺寸。
                return enqueue(.configuration(nil, "尺寸 \(configuration.width)×\(configuration.height)"), on: stream)
            }
            // 窗口正要变大小：先跟着窗口采，停稳再框住。
            enqueue(.configuration(.zero, "尺寸 \(configuration.width)×\(configuration.height)"), on: stream)
            fixedSourceRect = .zero
            if isFixed, let followFilter {
                isFixed = false
                enqueue(.filter(followFilter, sourceRect: .zero), on: stream)
            }
        }
    }

    func setRegion(_ visible: RemoteDesktopRegion?) {
        queue.async { [self] in
            guard scaler != nil else { return }
            let next = visible.flatMap {
                RemoteDesktopRegionPolicy.captureRegion(
                    visible: $0, current: region,
                    targetPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight), stream: (width, height))
            }
            guard next != region else { return }
            region = next
            resizeCapture(native: next != nil)
            // 屏幕静止时不会有新帧来：拿最后一张按新的一块马上重出。
            if let lastCapture { deliver(lastCapture, nanos: DispatchTime.now().uptimeNanoseconds) }
        }
    }

    /// 按区域取时要原生像素：开流时采集可能按整数倍缩小了（5K 屏给手机时采一半），这时改回原生；回到整块再改回去。
    /// 改配置是异步的，改完前到的帧还是旧尺寸，裁的矩形按每帧自己的尺寸算，只是那几帧没那么清楚。在 `queue` 上。
    private func resizeCapture(native: Bool) {
        guard let configuration else { return }
        let size = native ? (width: display.pixelWidth & ~1, height: display.pixelHeight & ~1) : baseCaptureSize
        guard size.width > 0, size.height > 0,
              configuration.width != size.width || configuration.height != size.height else { return }
        lock.lock()
        let stream = self.stream
        lock.unlock()
        guard let stream else { return }
        configuration.width = size.width
        configuration.height = size.height
        captureFrameSize = CGSize(width: size.width, height: size.height)
        enqueue(.configuration(nil, "尺寸 \(size.width)×\(size.height)"), on: stream)
    }

    /// 按此刻的窗口列表决定怎么采，不一样就换（在 `queue` 上）。查一次窗口列表约 0.3 ms。
    func updateWindowCapture(_ windowID: UInt32, info: [SCStreamFrameInfo: Any]?, isIdle: Bool, now: UInt64) {
        guard let pid = windowOwnerPID, let fixedCapture,
              // 全程跟着窗口采的不用逐帧看它挪没挪，只防着窗口关了、App 铺满了屏幕。
              now &- layoutCheckedAt >= (isIdle || preferFollowWindowCapture ? Self.idleLayoutCheckNanos : Self.layoutCheckNanos)
        else { return }
        layoutCheckedAt = now
        let windows = RemoteDesktopWindows.windows(ofPID: pid)
        guard let window = windows.first(where: { $0.id == windowID })?.bounds else {
            if followOwnFullScreen(windowID, siblings: windows) {
                missingSince = nil
                popupCapture?.stop()
                return
            }
            // 框住采的时候窗口关了、它的 App 退了，流不会自己停，这里替系统报。进、出全屏的过渡期间也查不到，等一等再认。
            if RemoteDesktopWindows.entry(id: windowID) == nil {
                let since = missingSince ?? now
                missingSince = since
                if RemoteDesktopWindows.isClosedForGood(missingNanos: now &- since, ownerAlive: kill(pid, 0) == 0 || errno == EPERM) {
                    return reportWindowGone()
                }
                // 这段时间系统可能不出帧，没人来触发检查：自己再看。
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                    guard let self, display.windowID == windowID, missingSince != nil else { return }
                    layoutCheckedAt = 0
                    updateWindowCapture(windowID, info: nil, isIdle: false, now: DispatchTime.now().uptimeNanoseconds)
                }
                return
            }
            missingSince = nil
            ownFullScreen = nil
            popupCapture?.stop()
            // 最小化了、换了桌面：跟着窗口采，照系统的来。
            return setFixed(nil)
        }
        missingSince = nil
        ownFullScreen = nil
        if preferFollowWindowCapture {
            popupCapture?.stop()
            if isFixed { setFixed(nil) }
            return
        }
        if let layout = windowLayout, layout.bounds != window {
            windowLayout = (window, now)
            fixedRebindFailures = 0
            recheckLayoutWhenSettled(windowID)
            return setFixed(nil)
        }
        if windowLayout == nil {
            windowLayout = (window, now)
            if !isFixed { recheckLayoutWhenSettled(windowID) }
        }
        let isSettled = now &- (windowLayout?.since ?? now) >= Self.layoutSettleNanos
        capturePlanner.forgetStale(window: window, id: windowID, windows: windows)
        if isSettled, !isFixed, let frame = Self.frameRects(info), frame.scale > 0,
           RemoteDesktopWindows.matches(frame.screen, window) {
            capturePlanner.learn(captured: CGSize(width: frame.content.width / frame.scale, height: frame.content.height / frame.scale),
                                 window: window, id: windowID, windows: windows)
        }
        let popups = capturePlanner.popups(window: window, id: windowID, windows: windows)
        let canFix = fixedCapture.sourceRect(for: window) != nil
        if !canFix, isSettled {
            rebindFixedCaptureIfNeeded(window: window, windowID: windowID, now: now)
        }
        popupCapture?.update(window: window, popups: canFix ? popups.map(\.bounds) : [])
        guard canFix, popups.isEmpty || popupCapture != nil else { return setFixed(nil) }
        if isFixed || isSettled { setFixed(window) }
    }

    /// 窗口被迁入 `RemoteWindowStage` 虚拟屏或挪回另一块物理屏后，原 `fixedCapture.displayFrame` 不再覆盖它：
    /// 后台刷新一次 `SCShareableContent`，将 `fixedCapture` 与 `popupCapture` 重绑到窗口此刻所在的显示器。
    private func rebindFixedCaptureIfNeeded(window: CGRect, windowID: UInt32, now: UInt64) {
        guard !fixedRebindInFlight, now &- lastFixedRebindNanos >= Self.fixedRebindDelay(failures: fixedRebindFailures) else { return }
        let screens = RemoteDesktopWindows.screens()
        guard screens.contains(where: { $0.contains(window) }) else { return }
        fixedRebindInFlight = true
        lastFixedRebindNanos = now
        let center = CGPoint(x: window.midX, y: window.midY)
        Task { [weak self] in
            let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let self else { return }
            let matchedDisplay = refreshed?.displays.first { $0.frame.contains(center) }
            let matchedWindow = refreshed?.windows.first { $0.windowID == windowID }
            let newFixed: FixedWindowCapture? = if let matchedDisplay, let matchedWindow {
                FixedWindowCapture(filter: SCContentFilter(display: matchedDisplay, including: [matchedWindow]),
                                   displayFrame: matchedDisplay.frame)
            } else {
                nil
            }
            let newDisplayID = matchedDisplay?.displayID
            self.queue.async { [weak self] in
                guard let self else { return }
                self.fixedRebindInFlight = false
                guard self.display.windowID == windowID else { return }
                guard let newFixed, let newDisplayID, self.fixedCapture?.displayFrame != newFixed.displayFrame else {
                    self.fixedRebindFailures += 1
                    return
                }
                self.fixedRebindFailures = 0
                self.fixedCapture = newFixed
                self.popupCapture?.stop()
                self.popupCapture = self.onPopupOverlay.map { handler in
                    RemotePopupOverlayCapture(windowID: windowID, displayFrame: newFixed.displayFrame,
                                              pixelScale: RemoteDesktopWindows.pixelScale(of: newDisplayID),
                                              onChange: handler)
                }
                self.setFixed(nil)
                self.recheckLayoutWhenSettled(windowID)
            }
        }
    }

    /// 离上次重绑至少隔这么久：先半秒，绑不上就逐次加倍、最多 8 秒（窗口再挪一次就从头算）。
    /// 窗口所在的屏不在可采的清单里（镜像屏、别的 App 的虚拟屏）时怎么刷新都绑不上，而刷新一次要系统把所有 App、窗口整理一遍。
    static func fixedRebindDelay(failures: Int) -> UInt64 {
        500_000_000 << UInt64(min(max(failures, 0), 4))
    }

    /// 看的窗口不在屏幕上时，它的 App 正拿别的窗口拼成整屏就改采那一整屏（画面和输入都接着走），返回 true。
    private func followOwnFullScreen(_ windowID: UInt32, siblings: [RemoteDesktopWindows.Entry]) -> Bool {
        guard let bounds = RemoteDesktopWindows.ownFullScreen(replacing: windowID, in: siblings,
                                                              screens: RemoteDesktopWindows.screens())?.backdrop.bounds,
              let capture = ownFullScreenCapture?.capture(for: bounds) else { return false }
        if ownFullScreen != bounds { setOwnFullScreen(capture, bounds: bounds) }
        ownFullScreen = bounds
        return true
    }

    private func setOwnFullScreen(_ capture: FixedWindowCapture, bounds: CGRect) {
        guard let stream = lock.withLock({ self.stream }), let sourceRect = capture.sourceRect(for: bounds) else { return }
        // `fixedRegion` 留着原来的：换的途中还按窗口那一小块出的帧由 `showsWindowInPlace` 拦掉。
        windowLayout = (bounds, DispatchTime.now().uptimeNanoseconds)
        isFixed = true
        fixedSourceRect = sourceRect
        enqueue(.filter(capture.filter, sourceRect: sourceRect), on: stream)
        enqueue(.configuration(sourceRect, "范围"), on: stream)
        AppLogger.notice("远程桌面：\(self.display.windowID ?? 0) 号窗口的 App 自己铺满了屏幕，改采它的整屏 "
                         + "\(Int(bounds.width))×\(Int(bounds.height))", category: RemoteLog.category)
    }

    /// 画面不动时系统不再出帧，没人来触发检查：停稳之后自己看一次，免得下一次悬停的第一帧还是老采法。
    private func recheckLayoutWhenSettled(_ windowID: UInt32) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.layoutSettleNanos) + 20_000_000)) { [weak self] in
            guard let self, display.windowID == windowID else { return }
            layoutCheckedAt = 0
            updateWindowCapture(windowID, info: nil, isIdle: false, now: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// nil = 跟着窗口采。换的途中系统会按「整块屏」出一两帧，由 `showsWindowInPlace` 拦掉。
    private func setFixed(_ window: CGRect?) {
        let sourceRect = window.flatMap { fixedCapture?.sourceRect(for: $0) } ?? .zero
        let wantsFixed = !sourceRect.isEmpty
        lock.lock()
        let stream = self.stream
        lock.unlock()
        guard let stream, let followFilter, let fixedCapture, wantsFixed != isFixed || fixedSourceRect != sourceRect else { return }
        fixedSourceRect = sourceRect
        if wantsFixed { fixedRegion = window }
        let changesFilter = wantsFixed != isFixed
        isFixed = wantsFixed
        // 先后有讲究：中间态要是「整块屏」（认得出来），不能是「跟着窗口、却按屏幕坐标裁」（认不出来，画面是错位的）。
        if changesFilter, wantsFixed { enqueue(.filter(fixedCapture.filter, sourceRect: sourceRect), on: stream) }
        enqueue(.configuration(sourceRect, "范围"), on: stream)
        if changesFilter, !wantsFixed { enqueue(.filter(followFilter, sourceRect: sourceRect), on: stream) }
    }

    enum CaptureChange {
        /// 把 `configuration` 整份交给系统；给了 `sourceRect` 就在交的那一刻改上。文字只用来记日志。
        case configuration(CGRect?, String)
        case filter(SCContentFilter, sourceRect: CGRect)
        /// 整屏采集刷新幕帘排除列表：带代数校验，串行执行且旧代数绝不覆盖新 filter。
        case curtainFilter(SCContentFilter, generation: UInt64)
    }

    /// 改采集的设置要一个生效了再发下一个：`updateConfiguration` 和 `updateContentFilter` 同时在途时，后到的会把先到的冲掉，
    /// 留下「跟着窗口、却按屏幕坐标裁」这种组合（2026-12-17 实测，画面只剩一条边）。在 `queue` 上。
    func enqueue(_ change: CaptureChange, on stream: SCStream) {
        // 排着的最后一个也是整份交，执行时读到的就是最新的，不用再排。
        if case .configuration(nil, _) = change, case .configuration = pendingChanges.last?.change { return }
        if case .curtainFilter = change {
            pendingChanges.removeAll {
                if case .curtainFilter = $0.change { return true }
                return false
            }
        }
        pendingChanges.append((change, stream))
        applyNextChange()
    }

    private func applyNextChange() {
        guard !isApplyingChange, !pendingChanges.isEmpty else { return }
        let (change, stream) = pendingChanges.removeFirst()
        isApplyingChange = true
        let label = switch change {
        case .configuration(_, let what): what
        case .filter: "方式"
        case .curtainFilter: "帘幕排除"
        }
        let streamID = ObjectIdentifier(stream)
        let finish: @Sendable (Error?) -> Void = { [weak self] error in
            if let error {
                AppLogger.info("远程桌面：采集的\(label)没改成：\(error.localizedDescription)", category: RemoteLog.category)
            }
            guard let self else { return }
            queue.async { self.finishChange(streamID: streamID) }
        }
        switch change {
        case .configuration(let sourceRect, _):
            guard let configuration else { return finish(nil) }
            if let sourceRect { configuration.sourceRect = sourceRect }
            stream.updateConfiguration(configuration, completionHandler: finish)
        case .filter(let filter, let sourceRect):
            lock.withLock {
                contentFilter = filter
                contentSourceRect = sourceRect
            }
            stream.updateContentFilter(filter, completionHandler: finish)
        case .curtainFilter(let filter, let generation):
            guard isCurrentCurtainGeneration(generation) else { return finish(nil) }
            nonisolated(unsafe) let updatedFilter = filter
            stream.updateContentFilter(filter) { [weak self] error in
                if error == nil, let self {
                    self.lock.withLock {
                        if self.stream != nil, self.curtainFilterGeneration == generation {
                            self.contentFilter = updatedFilter
                        }
                    }
                }
                finish(error)
            }
        }
    }

    private func reportWindowGone() {
        let handler = lock.withLock {
            defer { onStop = nil }
            return onStop
        }
        handler?(RemoteDesktopCaptureError.windowNotFound)
    }

    private func finishChange(streamID: ObjectIdentifier) {
        guard let stream = lock.withLock({ self.stream }), ObjectIdentifier(stream) == streamID else { return }
        isApplyingChange = false
        applyNextChange()
    }

    private static func frameRects(_ info: [SCStreamFrameInfo: Any]?) -> (content: CGRect, screen: CGRect, scale: CGFloat)? {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? {
            (info?[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        guard let content = rect(.contentRect), let screen = rect(.screenRect),
              let scale = (info?[.contentScale] as? NSNumber)?.doubleValue else { return nil }
        return (content, screen, scale)
    }

    /// 这一帧里窗口在不在该在的位置：换采法途中的「整块屏」、窗口挪走之后还按旧范围采的，都不能交出去。
    func showsWindowInPlace(_ info: [SCStreamFrameInfo: Any]?) -> Bool {
        guard let screen = Self.frameRects(info)?.screen, let window = windowLayout?.bounds,
              !RemoteDesktopWindows.matches(screen, window) else { return true }
        if let displayFrame = fixedCapture?.displayFrame, RemoteDesktopWindows.matches(screen, displayFrame) { return false }
        if let fixedRegion, RemoteDesktopWindows.matches(screen, fixedRegion) { return false }
        return true
    }

    /// 这一帧附带的几何和上一帧不一样就报出去（在 `queue` 上）。
    func reportGeometry(_ info: [SCStreamFrameInfo: Any]?, captured: CVPixelBuffer) {
        func rect(_ key: SCStreamFrameInfo) -> CGRect? {
            (info?[key] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        guard let contentRect = rect(.contentRect), let screenRect = rect(.screenRect),
              let contentScale = (info?[.contentScale] as? NSNumber)?.doubleValue,
              let scaleFactor = (info?[.scaleFactor] as? NSNumber)?.doubleValue,
              contentScale > 0 else { return }
        let capturedSize = CGSize(width: contentRect.width / contentScale, height: contentRect.height / contentScale)
        var unionOrigin = screenRect.origin
        if let windowID = display.windowID,
           capturedSize.width > screenRect.width + 1 || capturedSize.height > screenRect.height + 1 {
            if let cached = cachedUnionLookup,
               RemoteDesktopWindows.matches(cached.screenRect, screenRect),
               abs(cached.capturedSize.width - capturedSize.width) <= 1,
               abs(cached.capturedSize.height - capturedSize.height) <= 1 {
                unionOrigin = cached.origin
            } else {
                let window = RemoteDesktopWindows.entry(id: windowID)
                if windowOwnerPID == nil { windowOwnerPID = window?.pid }
                unionOrigin = RemoteDesktopFrameGeometry.unionOrigin(
                    screenRect: screenRect, capturedSize: capturedSize, windowID: windowID, ownerPID: windowOwnerPID, window: window,
                    siblings: { RemoteDesktopWindows.windows(ofPID: $0, onScreenOnly: false) })
                cachedUnionLookup = (screenRect, capturedSize, unionOrigin)
            }
        } else {
            cachedUnionLookup = nil
        }
        guard let geometry = RemoteDesktopFrameGeometry.make(
                contentRect: contentRect, contentScale: contentScale, scaleFactor: scaleFactor, screenRect: screenRect,
                frameSize: CGSize(width: CVPixelBufferGetWidth(captured), height: CVPixelBufferGetHeight(captured)),
                unionOrigin: unionOrigin),
              geometry != lastGeometry else { return }
        lastGeometry = geometry
        // 应用窗口在 Mac 端被直接拉大/缩小时（非临时菜单弹出），同步更新 `display` 的原生像素尺寸，
        // 使窗口模式捏合放大（`setRegion`）与整屏模式一样能按最新原生像素切局部采集 + Metal 线性光 Lanczos 缩放。
        if abs(capturedSize.width - screenRect.width) <= 2, abs(capturedSize.height - screenRect.height) <= 2,
           geometry.bounds.width > 0, geometry.bounds.height > 0 {
            let backingScale = display.bounds.width > 0
                ? max(1, (CGFloat(display.pixelWidth) / display.bounds.width).rounded()) : max(1, CGFloat(scaleFactor.rounded()))
            display.bounds = geometry.bounds
            display.pixelWidth = max(2, Int((geometry.bounds.width * backingScale).rounded()) & ~1)
            display.pixelHeight = max(2, Int((geometry.bounds.height * backingScale).rounded()) & ~1)
        }
        lock.lock()
        currentContentFraction = geometry.contentFraction
        let handler = onGeometry
        lock.unlock()
        handler?(geometry)
    }

    /// 按这一帧的变化面积调采集帧率（在 `queue` 上）。改配置是异步的，改完前到的帧照常处理。
    func adjustRate(_ info: [SCStreamFrameInfo: Any]?, stream: SCStream, now: UInt64) {
        let rects = (info?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
        let fraction = rects.map { RemoteCaptureRateGovernor.dirtyFraction($0, frameSize: captureFrameSize) }
        adjustRate(dirtyFraction: fraction, stream: stream, now: now)
    }

    func adjustRate(dirtyFraction fraction: Double?, stream: SCStream, now: UInt64) {
        // RDMA 零编码直传不启用动态降频，避免局部变化时切 30fps 的异步 updateConfiguration 抖动。
        if preferRawBGRA && RemoteRDMAGeometry.supportsZeroCodec(width: width, height: height) { return }
        guard let rate = governor.frame(dirtyFraction: fraction, now: now), let configuration else { return }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(rate))
        AppLogger.debug("远程桌面：采集帧率 → \(rate) fps", category: RemoteLog.category)
        enqueue(.configuration(nil, "帧率 \(rate) fps"), on: stream)
    }
}

/// 框住窗口在屏幕上的那一块、只采这扇窗要用的东西。
nonisolated struct FixedWindowCapture: @unchecked Sendable {
    let filter: SCContentFilter
    /// 窗口所在显示器的范围（全局坐标）。
    let displayFrame: CGRect

    /// 给 `SCStreamConfiguration.sourceRect`（相对这块显示器）；窗口没有整个在这块屏上就框不全，返回 nil。
    func sourceRect(for window: CGRect) -> CGRect? {
        displayFrame.contains(window) ? window.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) : nil
    }
}

/// 采一个 App 在一块屏上的全部窗口要用的东西：开流时取好，中途铺满屏幕时当场就能换。
nonisolated struct OwnFullScreenCapture: @unchecked Sendable {
    let app: SCRunningApplication
    let displays: [SCDisplay]

    /// `bounds` 是铺满的那块屏的范围；开流之后才接上的屏不在清单里，返回 nil。
    func capture(for bounds: CGRect) -> FixedWindowCapture? {
        displays.first { RemoteDesktopWindows.matches($0.frame, bounds) }.map {
            FixedWindowCapture(filter: SCContentFilter(display: $0, including: [app], exceptingWindows: []), displayFrame: $0.frame)
        }
    }
}
