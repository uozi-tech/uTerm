import CoreGraphics
import Foundation

// MARK: - 桌面

extension RemoteHostConnection {
    private static let providerPreCaptureUnlockWait: Duration = .milliseconds(2500)
    private static let providerPreCaptureUnlockPoll: Duration = .milliseconds(40)

    var desktopStats: RemoteDesktopStreamerStats? {
        (desktops.values.first { $0.windowID == nil } ?? desktops.values.first)?.streamer.stats
    }

    /// 开桌面流：查开关与授权 → 定视频尺寸 → 建发送端并开始采集 → 在连接队列上先回「开流成功」再推第一帧。
    /// 被拒（没开开关、没屏幕录制授权、采集起不来）时回一条带 `failure` 的 `desktopStarted`，连接不断。
    ///
    /// 授权查询要等 tccd（见 `RemoteDesktopPermissions`），在主线程外跑；等的这几十毫秒里可能又来了一次开流
    /// 或连接断了，所以每次等完回来都要再认一次：只有同一目标的最后一次请求、且连接还在才继续。
    /// 不支持多路的老主控端只有一路，所有目标共用一个代次，后发者胜。
    func startDesktop(_ request: RemoteDesktopStartRequest) async {
        let channel = nextChannel
        nextChannel &+= 1
        let targetKey: DesktopStreamTargetKey = if !peerSupportsMultiStream {
            .fullDisplay
        } else if let w = request.windowID {
            .window(w)
        } else if request.virtualDisplay == true {
            .virtualDisplay
        } else {
            .fullDisplay
        }
        let generation = (desktopStartGenerations[targetKey] ?? 0) &+ 1
        desktopStartGenerations[targetKey] = generation
        let environment = server.desktopEnvironment
        func reject(_ failure: RemoteDesktopInfo.Failure, _ message: String) {
            link.send(RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopInfo(requestID: request.requestID, failure: failure, message: message))))
        }
        func rejectCapture(_ message: String) {
            reject(.captureFailed, environment.captureFailureMessage(message))
        }
        func isCurrentRequest() -> Bool {
            desktopStartGenerations[targetKey] == generation && !isClosed
        }
        guard environment.isEnabled() else {
            return reject(.disabled, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        // 多窗口并发上限：新开独立窗口且不是替换已有窗口时校验上限。
        if peerSupportsMultiStream, let requestedWindowID = request.windowID {
            let activeWindowCount = desktops.values.filter { $0.windowID != nil && $0.windowID != requestedWindowID }.count
            if activeWindowCount >= Self.maxConcurrentWindowStreams {
                return reject(.captureFailed, String(localized: "同时查看的远程窗口数量已达上限"))
            }
        }
        // 旁观：只看，不注入、不回传剪贴板、不开帘幕、不远程解锁。别的设备正看着时先不开（开了会把它挤掉），让人决定。
        let watching = request.watchOnly == true
        if watching, request.displaceViewer != true, let other = server.otherDesktopViewer(than: self) {
            AppLogger.notice("远程桌面：\(self.peerName) 想旁观，\(other) 正在看，先问它要不要挤掉", category: RemoteLog.category)
            link.send(RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopInfo(requestID: request.requestID, failure: .occupied,
                                  message: String(localized: "\(other) 正在看这台 Mac 的屏幕"), occupiedBy: other))))
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        func millis() -> Int { RemoteConnectTrace.millis(clock.now - started) }
        // 显示器就绪之后到建好推流器的各步（见函数末尾那条「开流计时（续）」）。
        var timing = RemoteDesktopOpenTiming()
        AppLogger.notice("远程桌面：收到 \(self.peerName) 的开流请求（连接接入后 \(RemoteConnectTrace.millis(clock.now - self.createdAt)) ms）",
                         category: RemoteLog.category)
        // 息屏要等显示器醒来（最多约 3 秒），和授权查询、准备显示器同时进行，不排在它们后面。
        // 准备显示器可能换出别的显示器，下面还会对真正要采的那块再确认一次（醒着时立即返回）。
        let earlyWake = Task { await environment.wakeDisplay(request.displayID ?? CGMainDisplayID()) }
        async let screenAuthorized = environment.screenCaptureAuthorized()
        async let postEventsAuthorized = environment.canPostEvents()
        let (canCapture, canPostEvents) = await (screenAuthorized, postEventsAuthorized)
        // 旁观或只读 Provider 会话当作不能控制：不建注入器、不调窗口大小、不提窗口、不回传剪贴板，帘幕与解锁也不给它。
        let canControl = canPostEvents && !watching && providerCanControl
        let authorizedAt = millis()
        guard isCurrentRequest() else { return }
        guard canCapture else {
            return reject(.screenPermission,
                          String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。"))
        }
        // 按需独立虚拟扩展屏：即使本机已接物理显示器，也为主控端新建一块 1:1 匹配尺寸的 2× HiDPI 虚拟屏。
        let wantsVirtualDisplay = request.virtualDisplay == true && request.windowID == nil
        var acquiredVirtualOwnerID: UUID?
        // 建好的虚拟扩展屏在登记进槽位之前，任何一条半路退出（被新请求顶掉、连接断了、被拒）都要还回去，别留孤儿屏。
        var handedVirtualDisplayToSlot = false
        defer {
            if !handedVirtualDisplayToSlot, let ownerID = acquiredVirtualOwnerID {
                environment.releaseVirtualDisplay(ownerID)
            }
        }
        var requestedDisplayID = request.displayID
        environment.setPreferredTextScale(request.displayTextScale)
        if wantsVirtualDisplay {
            let ownerID = UUID()
            if let virtualID = await environment.acquireVirtualDisplay(
                ownerID, (request.maxWidth, request.maxHeight), request.pointScale, request.maxFrameRate ?? 60
            ) {
                acquiredVirtualOwnerID = ownerID
                requestedDisplayID = virtualID
            } else {
                return rejectCapture(String(localized: "无法在这台 Mac 上创建虚拟扩展屏"))
            }
        } else if desktops.isEmpty || request.windowID == nil {
            // 已有活跃流时再开副窗口流，不要重设无头虚拟屏以免扰动现有画面。
            server.rememberDesktopRequest(peerID: peerID, .init(
                width: request.maxWidth, height: request.maxHeight, pointScale: request.pointScale,
                textScale: request.displayTextScale, maxFrameRate: request.maxFrameRate))
            environment.setPreferredRefreshRate(request.maxFrameRate)
            await environment.prepareDisplays((request.maxWidth, request.maxHeight), request.pointScale)
        }
        let preparedAt = millis()
        guard isCurrentRequest() else { return }
        guard var display = environment.display(requestedDisplayID) ?? (wantsVirtualDisplay ? nil : environment.display(nil)) else {
            return rejectCapture(String(localized: "找不到 Mac 的显示器"))
        }
        // 息屏时先把显示器叫醒再采集，否则 ScreenCaptureKit 找不到它。等的这会儿可能又来了新请求或断了。
        await earlyWake.value
        await environment.wakeDisplay(display.id)
        // 叫醒时系统可能换掉这块屏（无显示器的 Mac：睡着时放掉的虚拟屏、睡着的占位屏醒来都换成新号）。
        // 按醒来后的再取一次，别拿着已经撤掉的号去采。
        if let awake = environment.display(requestedDisplayID) ?? (wantsVirtualDisplay ? nil : environment.display(nil)) {
            display = awake
        }
        AppLogger.notice("远程桌面开流计时：授权 \(authorizedAt) ms · 准备显示器 \(preparedAt) ms · 显示器就绪 \(millis()) ms",
                         category: RemoteLog.category)
        guard isCurrentRequest() else { return }
        // 锁屏免密码直操：经服务端 Single-Flight 协调器统一拉起幕帘并自动解锁（或加入已有远控幕帘持有者集合），
        // 写入 `desktops[channel]` 前任何早退、取消或失败都会由 defer 立刻释放持有权，杜绝泄漏「已解锁 + 挂幕帘」。
        let curtainHolderID = UUID()
        var heldCurtain = false
        var handedCurtainToSlot = false
        defer {
            if heldCurtain, !handedCurtainToSlot {
                server.releaseCurtainHolder(curtainHolderID)
            }
        }
        // 锁屏免密码直操：原生配对走本地授权插件与幕帘；外部 Provider 声明 awaitExternalUnlock 时在开采首帧前
        // 同步等待并发发起的外部免密解锁把锁屏退掉（上限 2.5 秒），使首帧直接进入桌面、不闪出登录界面。
        if canControl, !watching {
            // 换显示器、换窗口：上一路刚停、Mac 正在锁屏时，等锁上了再看，否则会漏掉免密解锁。
            await server.waitForPendingSelfLock()
            guard isCurrentRequest() else { return }
            let wasLocked = environment.isScreenLocked()
            if !isProviderSession {
                heldCurtain = await server.acquireAutoUnlockIfNeeded(holderID: curtainHolderID, controllerName: peerName)
                guard isCurrentRequest() else { return }
            } else if wasLocked, request.awaitExternalUnlock == true {
                let unlockDeadline = clock.now + Self.providerPreCaptureUnlockWait
                while environment.isScreenLocked(), clock.now < unlockDeadline {
                    try? await Task.sleep(for: Self.providerPreCaptureUnlockPoll)
                    guard isCurrentRequest() else { return }
                }
            }
            if wasLocked, !environment.isScreenLocked() || !isProviderSession {
                // 无头 Mac 上上一代远控进程遗留的孤儿虚拟屏在锁屏时可能暂未撤回，等自动解锁或亮屏脉冲后才被系统撤掉；
                // 此处重新核对一次虚拟屏与目标 display，避免拿着刚被撤掉的旧 displayID 去开采集报「找不到显示器」。
                if !wantsVirtualDisplay, (desktops.isEmpty || request.windowID == nil) {
                    await environment.prepareDisplays((request.maxWidth, request.maxHeight), request.pointScale)
                    guard isCurrentRequest() else { return }
                }
                guard let postUnlock = environment.display(requestedDisplayID)
                    ?? (wantsVirtualDisplay ? nil : environment.display(nil)) else {
                    return rejectCapture(String(localized: "找不到 Mac 的显示器"))
                }
                if postUnlock.id != display.id {
                    await environment.wakeDisplay(postUnlock.id)
                    guard isCurrentRequest() else { return }
                    display = environment.display(requestedDisplayID)
                        ?? (wantsVirtualDisplay ? nil : environment.display(nil))
                        ?? postUnlock
                } else {
                    display = postUnlock
                }
            }
        }
        timing.mark("锁屏检查")
        // 只看一个窗口：先把它提到最前（盖住的窗口点不到，有时也采不到），再按它此刻的位置和大小当采集目标。
        var windowTitle: String?
        // 停流宽限期内的还原任务：若这次还是同一个窗口且继续调大小，取消它的延时还原并沿用原位置；否则被替换的窗口立即还原。
        if let windowID = request.windowID {
            windowRestoreTasks.removeValue(forKey: windowID)?.cancel()
            if request.windowFit == nil, let oldFrame = desktopWindowRestores.removeValue(forKey: windowID) {
                await Self.restoreFittedWindow((windowID, oldFrame), server: server, from: id)
                guard isCurrentRequest() else { return }
            }
        }
        if !peerSupportsMultiStream {
            for (restoredID, oldFrame) in desktopWindowRestores where restoredID != request.windowID {
                windowRestoreTasks.removeValue(forKey: restoredID)?.cancel()
                desktopWindowRestores.removeValue(forKey: restoredID)
                await Self.restoreFittedWindow((restoredID, oldFrame), server: server, from: id)
                guard isCurrentRequest() else { return }
            }
        }
        // 上一条连接没能放回去的同一个窗口（锁着屏时断开）：这次接着调它，结束时放回它最初的位置，
        // 而不是上一次留下的手机大小；也别让解锁后的那次还原把正在看的窗口改走。
        if let windowID = request.windowID, request.windowFit != nil, canControl,
           desktopWindowRestores[windowID] == nil,
           let frame = server.takePendingWindowRestore(windowID) {
            desktopWindowRestores[windowID] = frame
        }
        // 独立键鼠：输入直接投给窗口所在的进程，不动 Mac 上的指针，也就不用把窗口提到最前、把 App 变成当前 App。
        let independentInput = request.windowID != nil && request.windowIndependentInput == true && canControl
        // 窗口没调成要的大小、Mac 又锁着屏时：先不发画面，等调好（见 `awaitWindowFit`）。
        var awaitedFit: CGSize?
        if let windowID = request.windowID {
            var resized = false
            if canControl {
                if independentInput {
                    await environment.surfaceWindow(windowID)
                } else {
                    await environment.raiseWindow(windowID)
                }
                if let fit = request.windowFit,
                   let original = await fitStreamWindow(windowID, to: CGSize(width: fit.width, height: fit.height),
                                                        stages: independentInput) {
                    resized = true
                    if desktopWindowRestores[windowID] == nil { desktopWindowRestores[windowID] = original }
                }
            }
            guard isCurrentRequest() else { return abandonFittedWindow(windowID) }
            guard let window = environment.window(windowID) else {
                return rejectCapture(String(localized: "找不到要看的窗口，它可能已经关闭或挪到了别的桌面"))
            }
            display = window.display
            windowTitle = window.title
            if canControl, let fit = request.windowFit.map({ CGSize(width: $0.width, height: $0.height) }),
               RemoteWindowFitWait.mustWait(fit: fit, window: window.display.bounds.size, resized: resized,
                                            locked: environment.isScreenLocked()) {
                awaitedFit = fit
                AppLogger.notice("远程桌面：Mac 锁着屏，窗口暂未调成 \(Int(fit.width))×\(Int(fit.height)) 点"
                                 + "（现在 \(Int(window.display.bounds.width))×\(Int(window.display.bounds.height))），"
                                 + "先按当前尺寸出画面，解锁后再适配", category: RemoteLog.category)
            }
        }
        if request.windowID != nil { timing.mark("窗口就绪") }
        let size = RemoteDesktopGeometry.streamSize(
            displayPixels: CGSize(width: display.pixelWidth, height: display.pixelHeight),
            maxWidth: request.maxWidth, maxHeight: request.maxHeight)
        // 锁屏单窗口不再憋着首帧等解锁：直接报窗口当前尺寸并立即可交互，解锁后 `awaitWindowFit` 再原地改大小。
        let announced = display
        let announcedSize = size
        let device = peerName
        // 新手机（能解旁路精修帧）+ HEVC：10-bit 主流 + 旁路精修。老手机照旧，免得它把旁路帧当主流解。
        // 公网（蜂窝/跨网直连与中继）带宽紧：关闭 4:4:4 全色度，把有限比特全留给 10-bit 4:2:0 亮度文字边缘并启用低延迟 QP 上限控制；局域网照常开 4:4:4。
        let sidecar = request.codec == .hevc && request.sidecarRefine == true
        let chroma444 = !origin.path.isInternet && request.codec == .hevc && request.chroma444 == true
            && environment.supportsChroma444 && RemoteVideoEncoder.supportsHEVC444HardwareEncode(tenBit: sidecar)
        timing.mark("色度能力")
        if request.videoDatagrams == true, activeVideoDatagramChannel == nil, link.videoChannel == nil {
            await link.waitForCompanionVideo(limit: .milliseconds(80))
        }
        timing.mark("数据报通道")
        // 本机那一路 RDMA 还没人用、或只被空闲连接占着：交给这条要推流的连接（两条都在推流时不抢）。
        server.requestRDMA(for: self, streaming: true)
        if rdmaNegotiating, let rdmaSender {
            // 正在协商：最多等 450 ms（覆盖约 250 ms 的 QP 建链），等不到先用 HEVC 开流，连上后由 `rdmaDidActivate` 热切。
            await Self.waitForRDMANegotiation(rdmaSender, limit: .milliseconds(450))
        }
        timing.mark("RDMA 协商")
        // 上面几次等待期间可能又来了同一目标的开流、或连接断了：过时的请求到此为止，不登记槽位、不占桌面。
        guard isCurrentRequest() else { return }
        // 需要被这次开流替换的旧槽位：老客户端一律替换全部；多流客户端只替换同目标（整屏换整屏、虚拟屏换虚拟屏、同窗口换同窗口）。
        // 在所有等待之后才定，等待期间登记的槽位也算在内；从这里到登记新槽位之间不再有等待。
        let replacedSlots: [DesktopStreamSlot] = if !peerSupportsMultiStream {
            Array(desktops.values)
        } else if let requestedWindowID = request.windowID {
            desktops.values.filter { $0.windowID == requestedWindowID }
        } else if wantsVirtualDisplay {
            desktops.values.filter { $0.virtualDisplayOwnerID != nil }
        } else {
            desktops.values.filter { $0.windowID == nil && $0.virtualDisplayOwnerID == nil }
        }
        for old in replacedSlots {
            // 换流：调过大小的窗口上面已经处理过了（还原，或留给新的这条流），这里不再还原。
            // 多流客户端若在另一扇窗口重复打开同一目标（同一 App 窗口或虚拟扩展屏），必须通知旧通道关闭，
            // 否则原窗口收不到 `.closed` 会一直停在最后一帧假死；同窗口自身切流前已调用 `stop()` 递增 generation，
            // 会自然忽略旧通道的关闭消息。
            stopDesktop(channel: old.channel,
                        notify: peerSupportsMultiStream,
                        reason: String(localized: "已在另一个窗口中打开"),
                        restoresWindow: false, handsOff: true)
        }

        // 这扇窗口上次归还时留下的「别再动它」只管那时的流：旧流不还原就关掉时标记没人清，会把这一路的改尺寸全挡掉。
        if let windowID = request.windowID { suppressedRestoreWindowIDs.remove(windowID) }

        // 同一连接上的 UDP/P2P 视频数据报通道只给一路使用，其余并发流走可靠通道避免互踩。
        let video: (any RemoteVideoDatagramChannel)? = (request.videoDatagrams == true && activeVideoDatagramChannel == nil)
            ? link.videoChannel : nil
        let injector = canControl ? environment.makeInjector(display, independentInput) : nil
        // 按进程投递时 Mac 上的指针不动：主控端的指针跟着注入器自己记的位置走，形状也不取 Mac 上那个指针的。
        let ownsPointer = injector?.virtualPointer != nil
        timing.mark("注入器")
        if display.windowID != nil, canControl {
            AppLogger.info("远程桌面：窗口模式的输入\(ownsPointer ? "直接投给窗口所在的进程（不动 Mac 上的指针）" : "走全局通道（会动 Mac 上的指针）")",
                           category: RemoteLog.category)
        }
        let pointerLocation: (@Sendable () -> CGPoint?)? = ownsPointer
            ? { @Sendable [weak injector] in injector?.virtualPointer } : environment.cursorLocation
        // 开启旁路精修时主流走低延迟 10-bit 4:2:0（大幅降低手机硬解耗时与运动帧体积），画面静止后由旁路补发 10-bit 4:4:4 全色度精修帧。
        let streamChroma444 = chroma444 && !sidecar
        // 弱网 / 公网中继帧率封顶：单 TCP 中继（4G/5G 回落）封顶 30 fps，公网直连封顶 60 fps，局域网保留 120 fps。
        // 避免在 2 Mbps / 100 ms RTT 中继上跑 120 fps 把 28 KB 在途窗口打爆引发队头阻塞与高延迟。
        let pathCappedMaxFPS: Int? = switch origin.path {
        case .relay: min(request.maxFrameRate ?? 60, 30)
        case .direct, .customAddress: min(request.maxFrameRate ?? 60, 60)
        case .localNetwork: request.maxFrameRate
        }
        let negotiatedFrameRate = RemoteEncoderCapabilities.negotiatedFrameRate(
            codec: request.codec, width: size.width, height: size.height, tenBit: sidecar, chroma444: streamChroma444,
            requestedMax: pathCappedMaxFPS)
        timing.mark("编码能力")
        let rdmaZeroCodec = rdmaSender?.isActive == true
            && RemoteRDMAGeometry.supportsZeroCodec(width: size.width, height: size.height)
        let captureOptions = RemoteCaptureOptions(tenBit: sidecar, chroma444: streamChroma444,
                                                  stillChroma444: chroma444 && sidecar,
                                                  frameRate: negotiatedFrameRate,
                                                  preferRawBGRA: rdmaZeroCodec,
                                                  preferFollowWindowCapture: request.preferFollowWindowCapture == true)
        let chromeLookup = environment.windowChromeState
        var windowChrome: (@Sendable () -> RemoteDesktopWindows.ChromeState?)?
        if let id = display.windowID {
            windowChrome = { chromeLookup(id) }
        }
        let streamer = RemoteDesktopStreamer(
            link: link, channel: channel, codec: request.codec, width: size.width, height: size.height, display: display,
            sidecarRefine: sidecar, chroma444: chroma444, fullFrameRate: captureOptions.frameRate,
            sendsLatency: request.latencyStats == true, path: origin.path, video: video,
            rdma: rdmaBox,
            source: environment.buildSource(display: display, width: size.width, height: size.height, options: captureOptions),
            injector: injector,
            cursorLocation: pointerLocation,
            clipboard: canControl && peerTakesClipboard ? environment.clipboard : nil,
            onShareClipboard: canControl ? shareClipboardHandler : nil,
            isClipboardPushed: clipboardPushProbe,
            humanInput: server.humanInput, sendsPopups: request.popupOverlay == true,
            windowChrome: windowChrome,
            onFirstInput: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.server.desktopInputStarted(connection: self, channel: channel)
                    }
                }
            },
            onSourceStopped: { [weak self] error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppLogger.info("远程桌面采集停止：\(error?.localizedDescription ?? "无错误")", category: RemoteLog.category)
                        guard let self else { return }
                        let reason = self.server.desktopEnvironment.captureFailureMessage(String(localized: "Mac 上的屏幕采集已停止"))
                        self.stopDesktop(channel: channel, notify: true, reason: reason)
                    }
                }
            })
        timing.mark("推流器")
        AppLogger.notice("远程桌面开流计时（续）：\(timing.summary)", category: RemoteLog.category)
        let owner = display.windowID.flatMap { environment.windowOwner($0) }
        // 锁屏单窗口不再冻结首帧：立即发当前尺寸画面供按进程直操，解锁后由 `awaitWindowFit` 原地 retarget。
        let slot = DesktopStreamSlot(
            channel: channel, streamer: streamer, displayID: display.id, windowID: display.windowID,
            windowOwnerPID: owner?.pid,
            virtualDisplayOwnerID: acquiredVirtualOwnerID,
            canControl: canControl, watching: watching,
            wantsCursorImages: request.cursorImages == true, ownsPointer: ownsPointer, usesDatagrams: video != nil,
            curtainHolderID: heldCurtain ? curtainHolderID : nil,
            windowStream: display.windowID.flatMap { canControl ? ($0, request.maxWidth, request.maxHeight) : nil })
        slot.stagesWindow = independentInput && request.windowFit != nil
        if canControl, display.windowID != nil {
            slot.wantedFit = request.windowFit.map { CGSize(width: $0.width, height: $0.height) }
            slot.settledSize = display.bounds.size
        }
        desktops[channel] = slot
        handedVirtualDisplayToSlot = true
        handedCurtainToSlot = true
        if video != nil { activeVideoDatagramChannel = channel }
        desktopRoute.add(streamer)
        if let windowID = display.windowID, request.windowKeepFront == true, canControl {
            keepWindowFront(windowID, channel: channel)
        }
        server.claimDesktop(connection: self, channel: channel, canControl: canControl, watching: watching)
        setupScreenControl()
        let controlNote: String? = if canControl || watching {
            nil
        } else if !providerCanControl {
            String(localized: "当前会话仅允许观看，无法控制这台 Mac。")
        } else {
            RemoteDesktopPermissions.viewOnlyNote
        }
        let info = RemoteDesktopInfo(
            requestID: request.requestID, displayID: display.id,
            displayWidth: announced.bounds.width, displayHeight: announced.bounds.height,
            streamWidth: announcedSize.width, streamHeight: announcedSize.height, codec: request.codec, canControl: canControl,
            controlNote: controlNote,
            videoDatagrams: video != nil ? true : nil,
            displays: { let all = environment.listDisplays(); return all.isEmpty ? nil : all }(),
            windowID: display.windowID, windowTitle: windowTitle,
            chroma444: chroma444 ? true : nil,
            frameRate: captureOptions.frameRate,
            watchOnly: watching ? true : nil,
            rdmaRaw: rdmaZeroCodec ? true : nil,
            isVirtualDisplay: acquiredVirtualOwnerID != nil ? true : nil,
            appName: owner?.app,
            appPID: owner.map { Int32($0.pid) },
            appBundleID: owner.flatMap { environment.windowBundleID($0.pid) },
            appIconPNG: owner?.iconPNG)
        AppLogger.info("远程桌面：\(device) 开始\(watching ? "旁观" : "查看")，\(size.width)×\(size.height) \(request.codec.rawValue)"
                       + "\(chroma444 ? " 4:4:4" : "") \(captureOptions.frameRate)fps，可控制 \(canControl)（并发 \(self.desktops.count) 路）",
                       category: RemoteLog.category)
        Task {
            do {
                try await streamer.start()
            } catch {
                guard desktops[channel]?.streamer === streamer else { return }
                stopDesktop(channel: channel, notify: false)
                rejectCapture(String(localized: "Mac 上的屏幕采集无法启动：\(error.localizedDescription)"))
                return
            }
            guard desktops[channel]?.streamer === streamer, !isClosed else {
                streamer.stop()
                return
            }
            streamer.activate(started: RemoteMessage(.desktopStarted, channel: channel, payload: RemoteJSON.encode(info)))
            // 初始锁屏状态、光标形状排在 `desktopStarted` 之后发：对端要先靠它绑定通道，才接得到后续消息。
            sendScreenState(to: channel)
            if request.cursorImages == true { syncCursorShapes(pushInitialTo: channel) }
        }
        if let awaitedFit, let windowID = display.windowID {
            awaitWindowFit(awaitedFit, windowID: windowID, channel: channel)
        }
        keepWindowFitted(channel: channel)
    }

    /// 回窗口列表。没开远程桌面、没有屏幕录制授权时回空表加一句原因（没授权时系统不给窗口标题）。
    func listDesktopWindows(_ request: RemoteDesktopWindowListRequest) async {
        let environment = server.desktopEnvironment
        var list = RemoteDesktopWindowList(requestID: request.requestID, windows: [])
        if !environment.isEnabled() {
            list.message = String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。")
        } else if await !environment.screenCaptureAuthorized() {
            list.message = String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。")
        } else if let ids = request.thumbnailsFor {
            let range = RemoteDesktopWindowListRequest.thumbnailPixelRange
            let pixels = min(range.upperBound, max(range.lowerBound, request.thumbnailPixels ?? 480))
            // 只给列表里有的窗口截：主控端拿不到列表之外的窗口的画面。
            let listed = Set(environment.listWindows(.allSpaces).map(\.id))
            let wanted = ids.prefix(RemoteDesktopWindowListRequest.thumbnailBatch).filter(listed.contains)
            let found = await environment.windowThumbnails(wanted, pixels)
            list.thumbnails = Dictionary(uniqueKeysWithValues: found.map { (String($0.key), $0.value) })
        } else {
            list.windows = environment.listWindows(.allSpaces)
            // 图标只给认得它的主控端；只带列表里出现的 App。
            if peerSupportsWindowIcons {
                let apps = Set(list.windows.map(\.app))
                let icons = environment.listWindowIcons(list.windows).filter { apps.contains($0.key) }
                if !icons.isEmpty { list.icons = icons }
            }
        }
        guard !isClosed else { return }
        link.send(RemoteMessage(.desktopWindowList, payload: RemoteJSON.encode(list)))
    }

    /// 回装着的 App，或其中几个的图标。
    func listDesktopApps(_ request: RemoteDesktopAppsRequest) async {
        let environment = server.desktopEnvironment
        var list = RemoteDesktopAppList(requestID: request.requestID)
        if !environment.isEnabled() {
            list.message = String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。")
        } else if let ids = request.iconsFor {
            list.icons = await environment.appIcons(Array(ids.prefix(RemoteDesktopAppsRequest.iconBatch)))
        } else {
            list.apps = await environment.listApps()
        }
        guard !isClosed else { return }
        link.send(RemoteMessage(.desktopAppList, payload: RemoteJSON.encode(list)))
    }

    /// 打开一个 App，把它的窗口回给主控端。打开 App 算控制这台 Mac：门禁和注入键鼠一样（「辅助功能」授权），
    /// 锁着屏时也不做。
    func launchDesktopApp(_ request: RemoteDesktopAppLaunchRequest) async {
        let environment = server.desktopEnvironment
        func reply(_ window: RemoteDesktopWindowSummary?, _ message: String? = nil) {
            guard !isClosed else { return }
            link.send(RemoteMessage(.desktopAppLaunchResult, payload: RemoteJSON.encode(
                RemoteDesktopAppLaunchResult(requestID: request.requestID, window: window, message: message))))
        }
        guard environment.isEnabled() else {
            return reply(nil, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        guard providerCanControl else {
            return reply(nil, String(localized: "当前会话仅允许观看，无法打开 App。"))
        }
        guard await environment.canPostEvents() else {
            return reply(nil, RemoteDesktopPermissions.viewOnlyNote)
        }
        guard !environment.isScreenLocked() else {
            return reply(nil, String(localized: "Mac 已锁定。请先解锁，再打开 App。"))
        }
        guard let app = await environment.listApps().first(where: { $0.id == request.id }) else {
            return reply(nil, String(localized: "找不到这个 App，它可能已被移走或删除。"))
        }
        // 从手机的 Mac 面板里直接打开时显示器可能睡着，这时窗口列不出来。
        if let display = environment.display(nil) { await environment.wakeDisplay(display.id) }
        guard !isClosed else { return }
        let device = peerName
        do {
            let window = try await environment.launchApp(app.id, request.activate)
            AppLogger.info("远控：\(device) 打开 App \(app.name)：\(window.map { "窗口 \($0.id)" } ?? "没有窗口")",
                           category: RemoteLog.category)
            reply(window)
        } catch {
            AppLogger.notice("远控：\(device) 打开 App \(app.name) 失败：\(error.localizedDescription)", category: RemoteLog.category)
            reply(nil, String(localized: "无法打开 \(app.name)：\(error.localizedDescription)"))
        }
    }

    /// 主控端的画布变了（转屏、键盘弹出收起、代理窗拖拽）：不停流，把正在看的窗口改成新的大小，流原地换尺寸
    /// （`RemoteDesktopStreamer.retarget`）。高频拖拽时采用 latest-wins 合并，仅保留最新尺寸，避免旧尺寸串行排队拖慢响应。
    func refitDesktopWindow(_ fit: RemoteDesktopFit, channel: UInt32) {
        guard let slot = desktops[channel], slot.canControl else { return }
        if slot.fitWaitTask != nil {
            // 还在等锁屏解开后调大小：换成新要的大小，到时候按它调。
            slot.wantedFit = CGSize(width: fit.width, height: fit.height)
            slot.pendingFit = CGSize(width: fit.width, height: fit.height)
            return
        }
        if fit.live != true {
            slot.wantedFit = CGSize(width: fit.width, height: fit.height)
            slot.fitCorrections = 0
        }
        slot.queuedRefit = fit
        runQueuedRefits(slot)
    }

    private func runQueuedRefits(_ slot: DesktopStreamSlot) {
        let channel = slot.channel
        guard slot.refitTask == nil else { return }
        slot.refitTask = Task { [weak self] in
            while let self, !self.isClosed, let currentSlot = self.desktops[channel],
                  currentSlot === slot, let nextFit = currentSlot.queuedRefit {
                currentSlot.queuedRefit = nil
                await self.performWindowRefit(nextFit, channel: channel)
            }
            slot.refitTask = nil
        }
    }

    func handleDesktopMenuRequest(_ request: RemoteDesktopMenuRequest, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID else { return }
        let environment = server.desktopEnvironment
        Task { [weak self] in
            guard let snapshot = await environment.readWindowMenu(windowID, request.path) else {
                AppLogger.info("远程桌面：读取窗口 \(windowID) 菜单栏失败（path=\(request.path?.description ?? "root")）",
                               category: RemoteLog.category)
                return
            }
            guard let self, !self.isClosed, self.desktops[channel] === slot else { return }
            self.link.send(RemoteMessage(.desktopMenuSnapshot, channel: channel, payload: RemoteJSON.encode(snapshot)))
        }
    }

    func handleWindowTopologySubscribe(_ enabled: Bool) {
        windowTopologySubscription &+= 1
        if !enabled {
            stopWindowTopology()
            return
        }
        guard windowTopologyMonitor == nil else { return }
        let environment = server.desktopEnvironment
        guard environment.isEnabled(), let factory = environment.makeWindowTopologyMonitor else { return }
        let includeIcons = peerSupportsWindowIcons
        let subscription = windowTopologySubscription
        Task { [weak self] in
            guard await environment.screenCaptureAuthorized() else { return }
            guard let self, !self.isClosed, self.windowTopologySubscription == subscription,
                  self.windowTopologyMonitor == nil, environment.isEnabled() else { return }
            let monitor = factory(includeIcons) { [weak self] update in
                guard let self, !self.isClosed else { return }
                // 和窗口列表请求一样每次都看开关：Mac 上关了远程桌面，窗口标题、App 名就不再往外送。
                guard environment.isEnabled() else {
                    self.stopWindowTopology()
                    return
                }
                self.link.send(RemoteMessage(.desktopWindowTopology, payload: RemoteJSON.encode(update)))
            }
            self.windowTopologyMonitor = monitor
            monitor.start()
        }
    }

    /// Mac 上关了远程桌面、主控端退订、连接断开时：停掉拓扑推送。
    func stopWindowTopology() {
        windowTopologyMonitor?.stop()
        windowTopologyMonitor = nil
    }

    func handleDesktopMenuInvoke(_ invoke: RemoteDesktopMenuInvoke, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID, slot.canControl else { return }
        let environment = server.desktopEnvironment
        Task {
            _ = await environment.invokeWindowMenu(windowID, invoke.path, invoke.expectedTitle)
        }
    }

    func handleDesktopWindowAction(_ request: RemoteDesktopWindowAction, channel: UInt32) {
        guard let slot = desktops[channel], let windowID = slot.windowID, slot.canControl else { return }
        let environment = server.desktopEnvironment
        let streamer = slot.streamer
        switch request.action {
        case .focusGained:
            streamer.setRemoteWindowFocused(true)
            return
        case .focusLost:
            streamer.setRemoteWindowFocused(false)
            return
        case .toggleFullScreen:
            break
        }
        Task { [weak streamer] in
            _ = await environment.toggleWindowFullScreen(windowID)
            // 原生全屏过渡动画约 0.5–0.8 秒：动作触发后与动画落定后分别补查一次全屏态与红绿灯。
            // 仅弱持有 streamer：sleep 期间连接断了就不用再查。
            streamer?.refreshWindowChromeNow()
            try? await Task.sleep(for: .milliseconds(300))
            streamer?.refreshWindowChromeNow()
            try? await Task.sleep(for: .milliseconds(600))
            streamer?.refreshWindowChromeNow()
        }
    }

    private func performWindowRefit(_ fit: RemoteDesktopFit, channel: UInt32) async {
        guard !isClosed, let slot = desktops[channel], let target = slot.windowStream else { return }
        // 借出的窗口已经还给坐在这台 Mac 前的人了，流马上就停：晚到的改尺寸不能再动它。
        guard !suppressedRestoreWindowIDs.contains(target.windowID) else { return }
        let environment = server.desktopEnvironment
        let fitSize = CGSize(width: fit.width, height: fit.height)
        // 跨屏停泊窗：在停泊的外角原地调尺寸（和停泊时同一条规则），绝不走 `fitInPlace` 把窗口拖回可见物理屏或污染 `desktopWindowRestores`。
        if let peerID, server.screenBridge.homeFrame(for: target.windowID, peerID: peerID) != nil {
            let clock = ContinuousClock()
            let started = clock.now
            if fit.live != true { slot.streamer.holdForRetarget() }
            guard let bounds = await server.screenBridge.resizeParkedWindow(target.windowID, to: fitSize, peerID: peerID) else {
                if fit.live != true { slot.streamer.cancelRetargetHold() }
                return
            }
            slot.streamer.notifyWindowMovedExternally(bounds: bounds)
            if fit.live == true { return }
            guard !isClosed, desktops[channel] === slot, let window = environment.window(target.windowID) else {
                slot.streamer.cancelRetargetHold()
                return
            }
            let size = RemoteDesktopGeometry.streamSize(
                displayPixels: CGSize(width: window.display.pixelWidth, height: window.display.pixelHeight),
                maxWidth: target.maxWidth, maxHeight: target.maxHeight)
            AppLogger.info("远程桌面：停泊窗改大小 \(RemoteConnectTrace.millis(clock.now - started)) ms，流原地换成 \(size.width)×\(size.height)",
                           category: RemoteLog.category)
            slot.streamer.retarget(display: window.display, width: size.width, height: size.height)
            return
        }
        // 拖拽进行中（live == true）走零冻结快路径：
        // - 不调用 holdForRetarget()（画面流全程保持 60–120 FPS 不冻结）；
        // - 不调用 settle() 休眠等待，也不触发 SCStream.updateConfiguration / 重建编码器；
        // - 单次 AXSize（~1–2 ms）后 SCStream 下一个 VSync 自动带出缩放后的实时窗口与 contentFraction，
        //   等用户松手（live != true）再执行一次完整的原生 2× Retina retarget。
        if fit.live == true, let liveFit = environment.liveFitWindow {
            let original = await liveFit(target.windowID, fitSize)
            if let original, desktopWindowRestores[target.windowID] == nil {
                desktopWindowRestores[target.windowID] = original
            }
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        // 松手定稿：改窗口大小到新尺寸的第一帧之间的过渡画面一张都不送，主控端停在上一张上，等原生 2× 锐利新帧一次换完。
        slot.streamer.holdForRetarget()
        let original = await fitStreamWindow(target.windowID, to: fitSize, stages: slot.stagesWindow)
        // 第一次改它的大小时记下原来的位置，结束时还原到那儿。
        if let original, desktopWindowRestores[target.windowID] == nil {
            desktopWindowRestores[target.windowID] = original
        }
        guard !isClosed, desktops[channel] === slot, let window = environment.window(target.windowID) else {
            slot.streamer.cancelRetargetHold()
            return
        }
        let size = RemoteDesktopGeometry.streamSize(
            displayPixels: CGSize(width: window.display.pixelWidth, height: window.display.pixelHeight),
            maxWidth: target.maxWidth, maxHeight: target.maxHeight)
        AppLogger.info("远程桌面：改窗口大小 \(RemoteConnectTrace.millis(clock.now - started)) ms，流原地换成 \(size.width)×\(size.height)",
                       category: RemoteLog.category)
        slot.streamer.retarget(display: window.display, width: size.width, height: size.height)
        slot.settledSize = window.display.bounds.size
        keepWindowFitted(channel: channel)
        // 看着的时候 Mac 锁了屏、手机这时弹出 / 收起键盘：辅助功能改不动，画面照旧按窗口现在的大小走（留黑边），
        // 等解锁了再调（2026-11-27 真机：以前解锁后没人再调，下次连上来窗口还是这一次的大小）。
        if original == nil, environment.isScreenLocked(),
           !RemoteWindowFitWait.fits(fit: fitSize, window: window.display.bounds.size) {
            AppLogger.notice("远程桌面：Mac 锁着屏，窗口没调成 \(Int(fitSize.width))×\(Int(fitSize.height)) 点"
                             + "（现在 \(Int(window.display.bounds.width))×\(Int(window.display.bounds.height))），解锁后再调",
                             category: RemoteLog.category)
            awaitWindowFit(fitSize, windowID: target.windowID, channel: channel)
        }
    }

    private func awaitWindowFit(_ fit: CGSize, windowID: UInt32, channel: UInt32) {
        guard let slot = desktops[channel] else { return }
        slot.fitWaitTask?.cancel()
        slot.pendingFit = fit
        slot.fitWaitTask = Task { [weak self, weak slot] in
            let clock = ContinuousClock()
            var lastTry = clock.now
            // 这段等待里最近一次看到解锁的时刻：解锁后头几次常常还调不动，再试 `RemoteWindowFitWait.unlockGrace`。
            var unlockedAt: ContinuousClock.Instant?
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.windowFitPollInterval)
                guard !Task.isCancelled, let self, let slot, !self.isClosed, self.desktops[channel] === slot else { return }
                let environment = self.server.desktopEnvironment
                let locked = environment.isScreenLocked()
                guard !locked || clock.now - lastTry >= Self.windowFitLockedRetry else { continue }
                lastTry = clock.now
                let target = slot.pendingFit ?? fit
                let original = await self.fitStreamWindow(windowID, to: target, stages: slot.stagesWindow)
                guard !Task.isCancelled, !self.isClosed, self.desktops[channel] === slot else { return }
                if let original, self.desktopWindowRestores[windowID] == nil {
                    self.desktopWindowRestores[windowID] = original
                }
                // 调的这会儿手机又换了大小：接着按新的调，别拿旧的交差。
                if let newer = slot.pendingFit, newer != target {
                    lastTry = clock.now - Self.windowFitLockedRetry
                    continue
                }
                guard let window = environment.window(windowID) else {
                    // 窗口没了：放开，采集那头自己会停。
                    self.finishWindowFitWait(slot: slot, window: nil)
                    return
                }
                let stillLocked = environment.isScreenLocked()
                if stillLocked {
                    unlockedAt = nil
                } else if unlockedAt == nil {
                    unlockedAt = clock.now
                }
                if RemoteWindowFitWait.mustWait(fit: target, window: window.display.bounds.size, resized: original != nil,
                                                locked: stillLocked, unlockedFor: unlockedAt.map { clock.now - $0 }) { continue }
                AppLogger.notice("远程桌面：\(locked ? "锁屏时" : "解锁后")窗口调到了 \(Int(window.display.bounds.width))×"
                                 + "\(Int(window.display.bounds.height)) 点（要 \(Int(target.width))×\(Int(target.height))），开始发画面",
                                 category: RemoteLog.category)
                self.finishWindowFitWait(slot: slot, window: window.display)
                return
            }
        }
    }

    /// 为一条流调窗口的大小。输入按进程投递时放到虚拟屏上，免得在后面被盖住、App 停止绘制；锁着屏建不了屏、挪不动，
    /// 原地调，解锁后由 `keepWindowFitted` 再搬。同时还看着别的窗口时也原地调：放在同一块屏上会互相盖住。
    private func fitStreamWindow(_ windowID: UInt32, to size: CGSize, stages: Bool) async -> CGRect? {
        let environment = server.desktopEnvironment
        let stage = stages && !environment.isScreenLocked()
            && !server.isWatchingOtherWindow(than: windowID, replacing: peerSupportsMultiStream ? nil : id)
            ? environment.stageWindow : nil
        return await server.windowMoves.run(windowID) {
            if let stage { return await stage(windowID, size) }
            return await environment.fitWindow(windowID, size)
        }
    }

    /// 开流开到一半不要了（又点了别的、连接断了），窗口却已经调过：没有流会替它收尾，在这里放回去。
    private func abandonFittedWindow(_ windowID: UInt32) {
        guard desktopWindowRestores[windowID] != nil, !desktops.values.contains(where: { $0.windowID == windowID }) else { return }
        guard isClosed else { return scheduleWindowRestore(windowID) }
        guard let frame = desktopWindowRestores.removeValue(forKey: windowID) else { return }
        Task { [server, id] in await Self.restoreFittedWindow((windowID, frame), server: server, from: id) }
    }

    /// 等一小会儿再放回去，主控端马上按新尺寸再开同一个窗口时就不用折腾了。
    private func scheduleWindowRestore(_ windowID: UInt32) {
        windowRestoreTasks[windowID]?.cancel()
        windowRestoreTasks[windowID] = Task { [weak self] in
            try? await Task.sleep(for: Self.windowRestoreGrace)
            guard !Task.isCancelled, let self else { return }
            self.windowRestoreTasks.removeValue(forKey: windowID)
            // 等的时候新的流接手了：由它看完再放。
            guard !self.desktops.values.contains(where: { $0.windowID == windowID }),
                  let frame = self.desktopWindowRestores.removeValue(forKey: windowID) else { return }
            await Self.restoreFittedWindow((windowID, frame), server: self.server, from: self.id)
        }
    }

    /// 调完大小隔一会儿核对一次，不对就补：
    /// - 调的时候窗口停在别的桌面上、或者锁着屏：等够得着了再调（也才搬得上虚拟屏）。2026-12-28 真机：没锁屏时够不着，
    ///   以前就此放弃，要 1426×1003，窗口一直是 2560×1410。
    /// - 调好之后又被改走了（建虚拟屏时系统重排窗口、别的连接收尾）：按要的大小再调，最多 `maximumFitCorrections` 次。
    private func keepWindowFitted(channel: UInt32) {
        guard let slot = desktops[channel], slot.wantedFit != nil, let windowID = slot.windowID else { return }
        let environment = server.desktopEnvironment
        slot.fitKeepTask?.cancel()
        slot.fitKeepTask = Task { [weak self, weak slot] in
            var asksReach = true
            while !Task.isCancelled {
                if asksReach {
                    // 刚调完就问一次：现在够不着，刚才那次多半没调成。
                    let within = await environment.isWindowWithinReach(windowID)
                    guard !Task.isCancelled, let slot else { return }
                    slot.awaitsReach = !within || (slot.stagesWindow && environment.stageWindow != nil && environment.isScreenLocked())
                    asksReach = false
                }
                try? await Task.sleep(for: Self.windowFitKeepInterval)
                guard !Task.isCancelled, let self, let slot, !self.isClosed, self.desktops[channel] === slot,
                      let wanted = slot.wantedFit else { return }
                // 正在调、锁着屏：等它们完。跨屏借出去的窗口不归这里管。
                guard slot.fitWaitTask == nil, slot.refitTask == nil, !environment.isScreenLocked() else { continue }
                if let peerID = self.peerID, self.server.screenBridge.homeFrame(for: windowID, peerID: peerID) != nil { return }
                if slot.awaitsReach {
                    guard await environment.isWindowWithinReach(windowID) else { continue }
                    guard !Task.isCancelled, self.desktops[channel] === slot else { return }
                    AppLogger.notice("远程桌面：窗口够得着了，按 \(Int(wanted.width))×\(Int(wanted.height)) 点再调一次", category: RemoteLog.category)
                } else {
                    guard let settled = slot.settledSize, let now = environment.window(windowID)?.display.bounds.size,
                          !RemoteWindowFitWait.fits(fit: settled, window: now),
                          slot.fitCorrections < Self.maximumFitCorrections else { return }
                    slot.fitCorrections += 1
                    AppLogger.notice("远程桌面：窗口调好后又变成了 \(Int(now.width))×\(Int(now.height)) 点，再调一次", category: RemoteLog.category)
                }
                slot.awaitsReach = false
                // 调完它会重新开始核对。
                slot.queuedRefit = RemoteDesktopFit(width: wanted.width, height: wanted.height)
                self.runQueuedRefits(slot)
                return
            }
        }
    }

    /// 把为流调过大小的窗口放回去；改不动（锁着屏）就交给服务端，解锁后再放（`RemoteHostServer.restoreWindowLater`）。
    /// 2026-11-27 真机：锁着屏时手机断开，窗口一直留着手机的大小，下次连上来还当成它原来的样子。
    /// 另一条连接正看着它时不放，位置交过去（`RemoteHostServer.adoptWindowRestore`）。
    static func restoreFittedWindow(_ pending: (id: UInt32, frame: CGRect), server: RemoteHostServer, from connectionID: UUID) async {
        guard !server.adoptWindowRestore(pending.id, frame: pending.frame, from: connectionID) else { return }
        let environment = server.desktopEnvironment
        guard await !server.windowMoves.run(pending.id, { await environment.restoreWindow(pending.id, pending.frame) }) else { return }
        server.restoreWindowLater(pending.id, frame: pending.frame)
    }

    /// 不等了：流原地换成窗口现在的大小（`retarget` 放开冻结，下一张新尺寸的画面就是第一帧）。
    private func finishWindowFitWait(slot: DesktopStreamSlot, window: RemoteDesktopDisplay?) {
        slot.fitWaitTask = nil
        slot.pendingFit = nil
        guard let window else {
            slot.streamer.cancelRetargetHold()
            return
        }
        slot.settledSize = window.bounds.size
        if let target = slot.windowStream {
            let size = RemoteDesktopGeometry.streamSize(
                displayPixels: CGSize(width: window.pixelWidth, height: window.pixelHeight),
                maxWidth: target.maxWidth, maxHeight: target.maxHeight)
            slot.streamer.retarget(display: window, width: size.width, height: size.height)
        } else {
            slot.streamer.cancelRetargetHold()
        }
    }

    /// 这条流还在的时候把窗口保持在最前：每隔 `windowFrontInterval` 看一眼，它的 App 不是当前 App 了就再提一次。
    /// 被别的 App 盖住的窗口 macOS 不让它重绘，画面就停在最后一帧（2026-11-18 user 反馈）。
    private func keepWindowFront(_ windowID: UInt32, channel: UInt32) {
        guard let slot = desktops[channel] else { return }
        slot.frontTask?.cancel()
        slot.frontTask = Task { [weak self, weak slot] in
            var raises = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.windowFrontInterval)
                guard !Task.isCancelled, let self, let slot, !self.isClosed, self.desktops[channel] === slot else { return }
                let environment = self.server.desktopEnvironment
                guard !environment.windowAppIsFront(windowID) else { continue }
                raises += 1
                // 头几次每次都记，之后每 30 次记一行。
                if raises <= 3 || raises % 30 == 0 {
                    AppLogger.info("远程桌面：正在看的窗口退到了后面，重新提到最前（第 \(raises) 次）", category: RemoteLog.category)
                }
                await environment.raiseWindow(windowID)
            }
        }
    }

    /// 结束当前连接上的全部桌面流（被别的设备接管、Mac 上解除帘幕、或点击断开）。
    /// `handsOff`：紧接着就有新的流接手屏幕（见 `stopDesktop`）。
    func stopAllDesktops(notify: Bool, reason: String = "", restoresWindow: Bool = true, handsOff: Bool = false) {
        for channel in Array(desktops.keys) {
            stopDesktop(channel: channel, notify: notify, reason: reason, restoresWindow: restoresWindow, handsOff: handsOff)
        }
    }

    /// 结束桌面流。`notify` = 告诉手机（Mac 上断开、被别的设备接管、采集停了）。
    /// `handsOff` = 换流：新的流马上接手屏幕，不报「没人看了」。否则无头 Mac 的虚拟屏可能在新流刚建在它上面时被拆掉
    ///（会话中接上过真显示器时，没人看就立刻拆）。
    func stopDesktop(channel: UInt32, notify: Bool, reason: String = "", restoresWindow: Bool = true,
                     handsOff: Bool = false) {
        guard let slot = desktops.removeValue(forKey: channel) else { return }
        slot.cancelTasks()
        server.windowCorners.release(.init(connection: id, channel: channel))
        shareStreamStopped()
        if restoresWindow, let windowID = slot.windowID, suppressedRestoreWindowIDs.remove(windowID) != nil {
            // 已由跨屏归还（`.returnCommit`）或一键收回主动落位：保留落位坐标，不再用旧位置覆盖。
            windowRestoreTasks.removeValue(forKey: windowID)?.cancel()
            desktopWindowRestores.removeValue(forKey: windowID)
        } else if restoresWindow, !handsOff, let windowID = slot.windowID,
                  server.screenBridge.handleDesktopStreamStopped(windowID: windowID, peerID: peerID) {
            windowRestoreTasks.removeValue(forKey: windowID)?.cancel()
            desktopWindowRestores.removeValue(forKey: windowID)
        } else if restoresWindow, let windowID = slot.windowID, desktopWindowRestores[windowID] != nil {
            // 为这条流调过大小的窗口放回去。
            scheduleWindowRestore(windowID)
        } else if restoresWindow, let windowID = slot.windowID, !server.hasPendingWindowRestore(windowID),
                  !desktops.values.contains(where: { $0.windowID == windowID }),
                  !server.hasActiveWindowStream(windowID: windowID, excluding: id) {
            // 没有要放回的记录、也没排着等解锁后放回，且其他连接也没有在看同一窗口：交还为它留着的虚拟屏
            // （开流时挪不动、窗口却本来就在虚拟屏上的那种，见 `RemoteWindowStage.fit`）。没上过虚拟屏的窗口这一步什么都不做。
            server.desktopEnvironment.abandonWindow(windowID)
        }
        stopAudio(channel: channel, notify: nil)
        audioRequestGenerations[channel] = nil
        if activeVideoDatagramChannel == channel {
            activeVideoDatagramChannel = nil
        }
        releaseNativeTouch(channel: channel)
        desktopRoute.remove(channel: channel)
        slot.streamer.stop()
        if let virtualOwnerID = slot.virtualDisplayOwnerID {
            server.desktopEnvironment.releaseVirtualDisplay(virtualOwnerID)
        }
        virtualCursorStates.removeValue(forKey: channel)
        syncCursorShapes(pushInitialTo: nil)
        if let holderID = slot.curtainHolderID {
            slot.curtainHolderID = nil
            server.releaseCurtainHolder(holderID)
        }
        if desktops.isEmpty {
            teardownScreenControl()
        }
        server.releaseDesktop(connection: self, channel: channel, handsOff: handsOff)
        if notify {
            link.send(RemoteMessage(.closed, channel: channel, payload: Data(reason.utf8)))
        }
    }
}
