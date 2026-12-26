import CoreGraphics
import Foundation

// MARK: - 程序的屏幕会话（computer use）

extension RemoteHostConnection {
    /// 开程序的屏幕会话：「允许远程桌面」→ 屏幕录制（必需）、辅助功能（决定能不能操作）→ 叫醒显示器 → 取目标
    /// （窗口先提到最前）→ 登记指示条 → 回 70。不建编码器、不推流、不改窗口大小、不开帘幕、不碰人的远程桌面。
    func openComputerUse(_ request: RemoteComputerUseOpenRequest) async {
        let channel = nextChannel
        nextChannel &+= 1
        let environment = server.desktopEnvironment
        func reply(_ info: RemoteComputerUseInfo) {
            link.send(RemoteMessage(.computerUseOpened, channel: channel, payload: RemoteJSON.encode(info)))
        }
        func reject(_ failure: RemoteComputerUseInfo.Failure, _ message: String) {
            reply(RemoteComputerUseInfo(requestID: request.requestID, failure: failure, message: message))
        }
        guard environment.isEnabled() else {
            return reject(.disabled, String(localized: "Mac 未开启远程桌面。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        async let screenAuthorized = environment.screenCaptureAuthorized()
        async let postEventsAuthorized = environment.canPostEvents()
        let (canCapture, canControl) = await (screenAuthorized, postEventsAuthorized)
        guard !isClosed else { return }
        guard canCapture else {
            return reject(.screenPermission,
                          String(localized: "Mac 未授予 uTerm「屏幕录制」权限。在 Mac 的「设置 › 远程控制」中授权。"))
        }
        await environment.wakeDisplay(request.displayID ?? CGMainDisplayID())
        guard !isClosed else { return }
        let curtainHolderID = UUID()
        var heldCurtain = false
        var handedCurtainToSession = false
        defer {
            if heldCurtain, !handedCurtainToSession {
                server.releaseCurtainHolder(curtainHolderID)
            }
        }
        let controllerLabel = "\(peerName) · \(request.agentName)"
        if canControl, !isProviderSession {
            heldCurtain = await server.acquireAutoUnlockIfNeeded(holderID: curtainHolderID, controllerName: controllerLabel)
            guard !isClosed else { return }
        }
        guard var display = environment.display(request.displayID) ?? environment.display(nil) else {
            return reject(.captureFailed, String(localized: "找不到 Mac 的显示器"))
        }
        var title: String?
        if let windowID = request.windowID {
            if canControl { await environment.raiseWindow(windowID) }
            guard !isClosed else { return }
            guard let window = environment.window(windowID) else {
                return reject(.windowGone, String(localized: "找不到要操作的窗口，它可能已经关闭或挪到了别的桌面"))
            }
            display = window.display
            title = window.title
        }
        if let current = computerUse {
            stopComputerUse(channel: current.channel, reason: .released, notify: true)
        }
        let serverRef = self.server
        let session = RemoteComputerUseSession(
            channel: channel, agentName: request.agentName, deviceName: peerName, canControl: canControl, target: display,
            targetTitle: title, followsMainDisplay: request.displayID == nil, link: link, environment: environment,
            humanInput: server.humanInput,
            gate: server.agentInjectionGate,
            curtainHolderID: heldCurtain ? curtainHolderID : nil,
            autoUnlock: { [weak serverRef] holderID in
                guard let serverRef else { return false }
                return await serverRef.acquireAutoUnlockIfNeeded(holderID: holderID, controllerName: controllerLabel)
            },
            releaseCurtainHolder: { [weak serverRef] holderID in
                serverRef?.releaseCurtainHolder(holderID)
            })
        handedCurtainToSession = true
        session.onClose = { [weak self] _ in self?.computerUseEnded(channel: channel) }
        computerUse = session
        server.claimAgentViewer(connection: self, channel: channel, agentName: request.agentName, canControl: canControl)
        reply(RemoteComputerUseInfo(
            requestID: request.requestID, canControl: canControl,
            controlNote: canControl ? nil : RemoteComputerUseSession.noControlMessage,
            target: session.targetInfo,
            displays: { let all = environment.listDisplays(); return all.isEmpty ? nil : all }()))
        AppLogger.notice("远控：\(self.peerName) 上的 \(request.agentName) 开始操作这台 Mac 的屏幕"
                         + "（\(display.windowID.map { "窗口 \($0)" } ?? "显示器 \(display.id)")，可操作 \(canControl)）",
                         category: RemoteLog.category)
    }

    /// 结束程序的屏幕会话。`notify`：告诉主控端（Mac 上点了停止、换了新会话）。
    func stopComputerUse(channel: UInt32, reason: RemoteComputerUseClose.Reason, notify: Bool) {
        guard let session = computerUse, session.channel == channel else { return }
        session.close(reason: reason, notify: notify)
    }

    private func computerUseEnded(channel: UInt32) {
        guard computerUse?.channel == channel else { return }
        computerUse = nil
        server.releaseAgentViewer(connection: self, channel: channel)
    }
}

// MARK: - 光标形状

extension RemoteHostConnection {
    private static let virtualCursorQueue = DispatchQueue(label: "com.uozi.uTerm.remote.virtual-cursor", qos: .utility)

    /// 每 40 ms 同步一次光标形状：
    /// - 全局指针通道（`!ownsPointer`）：读 `CGSCurrentCursorSeed()` 并在变化时推系统光标位图；
    /// - 独立键鼠单窗通道（`ownsPointer`）：在虚拟光标移动时后台轻量 AX 命中测试解析 `iBeam` / `pointingHand` / `resize` / `arrow`，
    ///   不动宿主机物理光标、永不阻塞主线程，解决独立窗口内光标一直卡在默认箭头的问题。
    func syncCursorShapes(pushInitialTo initialChannel: UInt32?) {
        let wantsSystem = desktops.values.contains { $0.wantsCursorImages && !$0.ownsPointer }
        let wantsVirtual = desktops.values.contains { $0.wantsCursorImages && $0.ownsPointer && $0.windowOwnerPID != nil }
        guard wantsSystem || wantsVirtual else {
            stopCursorShapes()
            return
        }
        let environment = server.desktopEnvironment
        if cursorShapeTimer == nil {
            let tick: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if let signature = environment.cursorSignature, let image = environment.cursorImage {
                    let systemChannels = self.desktops.values.filter { $0.wantsCursorImages && !$0.ownsPointer }.map(\.channel)
                    if !systemChannels.isEmpty, let current = signature(), current != self.lastCursorSignature {
                        self.lastCursorSignature = current
                        if let shape = image() {
                            let payload = RemoteJSON.encode(shape)
                            for ch in systemChannels {
                                self.link.send(RemoteMessage(.desktopCursorImage, channel: ch, payload: payload))
                            }
                        }
                    }
                }
                self.pollVirtualCursors(forceChannel: nil)
            }
            tick()
            // `CGSCurrentCursorSeed()` 读取耗时约 50 ns，40 ms 轮询零开销且可实现近乎即时的指针形态同步。
            let timer = Timer(timeInterval: 0.04, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
            RunLoop.main.add(timer, forMode: .common)
            cursorShapeTimer = timer
        } else if let initialChannel, let slot = desktops[initialChannel] {
            if !slot.ownsPointer, let image = environment.cursorImage, let shape = image() {
                link.send(RemoteMessage(.desktopCursorImage, channel: initialChannel, payload: RemoteJSON.encode(shape)))
            } else if slot.ownsPointer {
                pollVirtualCursors(forceChannel: initialChannel)
            }
        }
    }

    private func pollVirtualCursors(forceChannel: UInt32?) {
        let now = ContinuousClock.now
        for (channel, slot) in desktops where slot.wantsCursorImages && slot.ownsPointer {
            guard let pid = slot.windowOwnerPID, pid > 0, let point = slot.streamer.currentVirtualPointer else { continue }
            var state = virtualCursorStates[channel] ?? VirtualCursorProbeState()
            if state.inFlight { continue }
            let normalized = slot.streamer.currentVirtualPointerNormalized
            let forced = forceChannel == channel
            let pointMoved: Bool = if let prev = state.lastPoint {
                abs(prev.x - point.x) >= 1.0 || abs(prev.y - point.y) >= 1.0
            } else {
                true
            }
            let normMoved: Bool = switch (state.lastNormalized, normalized) {
            case (let prev?, let cur?):
                abs(prev.x - cur.x) >= 0.0005 || abs(prev.y - cur.y) >= 0.0005
            case (nil, .some), (.some, nil):
                true
            case (nil, nil):
                false
            }
            let moved = pointMoved || normMoved
            if forced || moved {
                state.lastActiveAt = now
            }
            let warmupDue = state.warmupRetry && (state.lastProbeAt.map { now - $0 >= .milliseconds(100) } ?? true)
            let scrollFollowupDue = (now - state.lastActiveAt < .milliseconds(700))
                && (state.lastProbeAt.map { now - $0 >= .milliseconds(180) } ?? true)
            guard forced || moved || warmupDue || scrollFollowupDue else { continue }

            state.inFlight = true
            state.lastPoint = point
            state.lastNormalized = normalized
            state.lastProbeAt = now
            virtualCursorStates[channel] = state
            let windowID = slot.windowID
            Self.virtualCursorQueue.async { [weak self] in
                let resolved = RemoteVirtualWindowCursor.resolve(
                    pid: pid, windowID: windowID, at: point, normalized: normalized
                )
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.isClosed, self.desktops[channel] === slot else { return }
                        var updated = self.virtualCursorStates[channel] ?? VirtualCursorProbeState()
                        updated.inFlight = false
                        updated.warmupRetry = resolved.needsWarmupRetry
                        let changed = forced || updated.lastKind != resolved.kind
                        updated.lastKind = resolved.kind
                        self.virtualCursorStates[channel] = updated
                        if changed, let img = RemoteVirtualWindowCursor.image(for: resolved.kind) {
                            self.link.send(RemoteMessage(.desktopCursorImage, channel: channel, payload: RemoteJSON.encode(img)))
                        }
                    }
                }
            }
        }
    }

    func stopCursorShapes() {
        cursorShapeTimer?.invalidate()
        cursorShapeTimer = nil
        lastCursorSignature = nil
        virtualCursorStates.removeAll()
    }
}

// MARK: - 声音

extension RemoteHostConnection {
    /// 手机打开了扬声器：开一条声音流。先发格式，之后的声音包按它解。开不起来（Mac 上关了开关、编码器或采集起不来）
    /// 回一条没有编码的格式，带上原因，桌面流不受影响。
    func startAudio(_ request: RemoteDesktopAudioRequest, channel: UInt32, generation: Int) async {
        guard generation == audioRequestGenerations[channel], let current = desktops[channel],
              peerSupportsAudio else { return }
        stopAudio(channel: channel, notify: nil)
        let windowAppOnly = request.windowAppOnly == true && current.streamer.display.windowID != nil
        if windowAppOnly {
            appAudioChannels.insert(channel)
        } else {
            for other in audios.keys where !appAudioChannels.contains(other) { stopAudio(channel: other, notify: nil) }
        }
        let stream = audioStreams.next()
        let environment = server.desktopEnvironment
        func refuse(_ message: String) {
            link.send(RemoteMessage(.desktopAudioFormat, channel: channel, payload: RemoteJSON.encode(
                RemoteDesktopAudioFormat(stream: stream, codec: nil, message: message))))
        }
        guard environment.isAudioEnabled(), let makeSource = environment.makeAudioSource else {
            return refuse(String(localized: "Mac 未开启「允许传输声音」。在 Mac 的「设置 › 远程控制 › 高级」中开启。"))
        }
        let display = current.streamer.display
        let numbers = audioStreams
        let streamer = RemoteAudioStreamer(
            link: link, channel: channel, stream: stream, codecs: request.codecs,
            nextStream: { numbers.next() },
            linkInfo: Self.audioLinkInfo(link: link, path: origin.path, video: current.streamer,
                                         lossless: peerSupportsAudioLossless),
            datagrams: current.streamer.datagramChannel,
            source: makeSource(display, windowAppOnly),
            onSourceStopped: { [weak self] error in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppLogger.info("远程桌面声音采集停止：\(error?.localizedDescription ?? "无错误")", category: RemoteLog.category)
                        self?.stopAudio(channel: channel, notify: String(localized: "Mac 上的声音采集已停止"))
                    }
                }
            })
        audios[channel] = streamer
        do {
            let format = try await streamer.start()
            // 等采集起来的这段时间里，桌面流可能结束了、声音可能又被关了。
            guard audios[channel] === streamer, desktops[channel] != nil, !isClosed else {
                streamer.stop()
                return
            }
            link.send(RemoteMessage(.desktopAudioFormat, channel: channel, payload: RemoteJSON.encode(format)))
            server.desktopAudioChanged(connection: self, channel: channel, on: true)
            AppLogger.info("远程桌面：开始向 \(self.peerName) 传输声音（\(streamer.codec.rawValue)）", category: RemoteLog.category)
        } catch {
            guard audios[channel] === streamer else { return }
            audios[channel] = nil
            appAudioChannels.remove(channel)
            streamer.stop()
            if case RemoteAudioStreamerError.noCodec = error {
                refuse(String(localized: "Mac 无法编码手机支持的声音格式"))
            } else {
                refuse(String(localized: "Mac 上的声音采集无法启动：\(error.localizedDescription)"))
            }
        }
    }

    /// 声音档位要的链路情况（在连接队列上调）。直连走数据报时用发送节奏与丢包率；局域网 TCP 没有节奏，
    /// 用画面编码器眼下的码率当容量（画面码控对局域网的估计）；中继给固定档。
    static func audioLinkInfo(link: RemoteLink, path: RemoteLinkPath, video: RemoteDesktopStreamer,
                              lossless: Bool) -> () -> RemoteAudioPolicy.Link {
        let datagrams = video.datagramChannel != nil
        let stats = video.stats
        return {
            if datagrams, let state = link.datagramLinkState {
                return RemoteAudioPolicy.Link(path: .direct, capacity: state.pacingRate * 8, lossRate: state.lossRate,
                                              peerDecodesLossless: lossless)
            }
            if path == .relay { return RemoteAudioPolicy.Link(path: .relay) }
            let bitrate = stats.snapshot().bitrate
            return RemoteAudioPolicy.Link(path: .localNetwork, capacity: bitrate > 0 ? Double(bitrate) : nil,
                                          peerDecodesLossless: lossless)
        }
    }

    /// 停掉声音。`notify` 不为 nil 时告诉手机原因（它会把扬声器按钮复位并提示）。
    func stopAllAudio(notify reason: String?) {
        for channel in Array(audios.keys) { stopAudio(channel: channel, notify: reason) }
    }

    func stopAudio(channel: UInt32, notify reason: String?) {
        appAudioChannels.remove(channel)
        guard let streamer = audios.removeValue(forKey: channel) else { return }
        streamer.stop()
        if audios.isEmpty { server.desktopAudioChanged(connection: self, channel: channel, on: false) }
        if let reason {
            link.send(RemoteMessage(.desktopAudioFormat, channel: streamer.channel, payload: RemoteJSON.encode(
                RemoteDesktopAudioFormat(stream: streamer.stream, codec: nil, message: reason))))
        }
    }
}


/// 声音流号的计数器（加锁：连接在主线程上开新流，声音发送端在连接队列上换档）。
nonisolated final class RemoteAudioStreamNumbers: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16 = 0

    func next() -> UInt16 {
        lock.lock(); defer { lock.unlock() }
        value &+= 1
        return value
    }
}
