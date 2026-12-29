import Foundation

extension RemoteDesktopSession {
    // MARK: - 输入与控制

    /// 发一次输入（任意线程可调的连接发送，这里只取当前通道）。
    /// 指针移动同时经伴随 / 直连 UDP 快道发一份（带单调序号），避开局域网 Wi-Fi 上 TCP 偶发重传造成的移动粘滞。
    func send(_ input: RemoteDesktopInput) {
        if let external {
            if canControl { external.send(input) }
            return
        }
        guard let attachment, canControl else { return }
        nextInputSequence &+= 1
        let sequence = nextInputSequence
        let payload = input.encoded()
        #if os(macOS)
        if client.isRDMAActive {
            client.sendRDMAInput(channel: attachment.channel, sequence: sequence, payload: payload)
        }
        #endif
        if case let .move(x, y) = input {
            receiver.activeVideoChannel?.sendDesktopPointerMove(
                sequence: sequence, barrierSequence: lastBarrierInputSequence,
                x: x, y: y, channel: attachment.channel)
        } else {
            let barrier = lastBarrierInputSequence
            lastBarrierInputSequence = sequence
            if payload.count <= RemoteDesktopControlDatagram.maxDiscreteInputPayloadBytes,
               let fastChannel = receiver.activeVideoChannel {
                recentFastDiscreteInputs.append(RemoteDesktopControlDatagram.FastDiscreteInput(
                    sequence: sequence, barrierSequence: barrier, payload: payload))
                while recentFastDiscreteInputs.count > RemoteDesktopControlDatagram.maxDiscreteInputBatch
                    || recentFastDiscreteInputs.reduce(0, { $0 + $1.payload.count }) > RemoteDesktopControlDatagram.maxDiscreteInputBatchBytes {
                    recentFastDiscreteInputs.removeFirst()
                }
                fastChannel.sendDesktopDiscreteInputs(recentFastDiscreteInputs, channel: attachment.channel)
            } else {
                recentFastDiscreteInputs.removeAll(keepingCapacity: true)
            }
        }
        attachment.link.send(RemoteMessage(.desktopInput, channel: attachment.channel, payload: payload))
    }

    /// 能不能把手机上的图片 / 文字粘贴过去：有控制权，且 Mac 认得粘贴消息。
    var canPaste: Bool { canControl && (external?.acceptsPaste ?? client.supportsDesktopPaste) }

    /// 把一张图片或一段文字粘贴进 Mac 当前的前台 app（Mac 写剪贴板后按 ⌘V）。
    func paste(_ content: RemoteDesktopPaste) {
        if let external {
            guard canPaste else { return }
            do { try external.paste(content) } catch { onNote?(error.localizedDescription) }
            return
        }
        uploader()?.enqueue(content)
    }

    /// 同上，等内容全部交给链路才返回；发送的进度报给 `PasteProgressReporter`。不能粘贴、半路断开时抛错。
    func pasteAndWait(_ content: RemoteDesktopPaste) async throws {
        if let external {
            guard canPaste else { throw RemoteProtocolError.closed }
            try external.paste(content)
            return
        }
        guard let uploader = uploader() else { throw RemoteProtocolError.closed }
        let sink = PasteProgressReporter.sink
        let progress: (@Sendable (Int, Int) -> Void)? = sink.map { sink in
            { @Sendable sent, total in sink(PasteProgress.sending(sent, of: total)) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            uploader.enqueue(content, progress: progress) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// 能不能把文件（视频）贴过去：要有控制权，Mac 还得认得 `desktopPasteFile`。
    var canPasteFiles: Bool { canPaste && client.supportsDesktopPasteFiles }

    /// 粘贴一样东西并等它全部交给链路：图片 / 文字同 `pasteAndWait(_:)`；文件边读边传，Mac 收齐后放进剪贴板、按 ⌘V。
    func pasteAndWait(_ item: RemoteDesktopPasteItem) async throws {
        switch item {
        case .content(let content):
            try await pasteAndWait(content)
        case .file(let url, let name):
            guard let uploader = uploader() else { throw RemoteProtocolError.closed }
            guard client.supportsDesktopPasteFiles else { throw RemoteDesktopPasteFileError.macTooOld }
            let sink = PasteProgressReporter.sink
            let progress: (@Sendable (Int, Int) -> Void)? = sink.map { sink in
                { @Sendable sent, total in sink(PasteProgress.sending(sent, of: total)) }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                uploader.enqueueFile(at: url, name: name, progress: progress) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }
    }

    private func uploader() -> RemoteDesktopPasteUploader? {
        guard let attachment, canPaste else { return nil }
        if pasteUploader?.isFor(link: attachment.link, channel: attachment.channel) != true {
            pasteUploader = RemoteDesktopPasteUploader(link: attachment.link, channel: attachment.channel,
                                                       supportsChunks: client.supportsDesktopPasteChunks)
        }
        return pasteUploader
    }

    /// App 退到后台 / 回到前台。后台时画面没人看（显示层也不出图）。
    ///
    /// - 新 Mac（认得 `desktopPause`）：请它停止推流——iOS 给的约 30 s 后台时间里不再收满码率的帧，省电省射频；
    ///   回前台发「恢复」，Mac 恢复时自带关键帧。
    /// - 老 Mac：发了会被当未知消息断开整条连接，所以不发，Mac 照旧推流；接收端照收照确认、不解码不渲染，
    ///   回前台另要一个关键帧。见 `RemoteDesktopReceiver.setPaused`。
    ///
    /// 新 Mac 也同样让接收端暂停：暂停消息到达之前已在路上的帧照样只回确认、不解码。
    /// 回前台（包括从 inactive 回来）总会拿到一个关键帧，与改动前每次回前台都要关键帧的行为一致。
    func setBackgrounded(_ backgrounded: Bool) {
        if let external {
            self.backgrounded = backgrounded
            external.setPaused(backgrounded)
            return
        }
        self.backgrounded = backgrounded
        receiver.setPaused(backgrounded)
        attachment?.link.expectSteadyTraffic(!backgrounded, token: steadyTrafficToken)
        if backgrounded {
            sendPause(true)
        } else {
            client.retryGate.kick()
            if !sendPause(false) {
                requestKeyframe()
            }
        }
    }

    /// 发暂停 / 恢复。没有流（重连中）或 Mac 不认得时返回 false。
    @discardableResult
    func sendPause(_ paused: Bool) -> Bool {
        guard let attachment, client.supportsDesktopPause else { return false }
        attachment.link.send(RemoteMessage(.desktopPause, channel: attachment.channel,
                                           payload: RemoteJSON.encode(RemoteDesktopPauseRequest(paused: paused))))
        return true
    }

    /// 回到前台等场合主动要一个关键帧（解码出错时接收端会自己要）。
    func requestKeyframe() {
        receiver.requestKeyframe(force: true)
    }

    /// 用密码解锁 Mac 的锁屏。密码来自手机本机钥匙串（Face ID 取出），只经加密信道发一次。
    func unlock(password: String) async -> RemoteDesktopUnlockResult.Outcome {
        guard let attachment, supportsUnlock, !watchOnly else { return .notAllowed }
        let requestID = UUID()
        let request = RemoteDesktopUnlockRequest(requestID: requestID, password: password)
        attachment.link.send(RemoteMessage(.desktopUnlock, channel: attachment.channel, payload: RemoteJSON.encode(request)))
        return await withCheckedContinuation { continuation in
            unlockWaiters[requestID] = continuation
            // Mac 解锁要叫醒锁屏（约 2 秒）+ 输入 + 轮询 6 秒，再留出链路余量；超时当失败处理。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.unlockWaiters.removeValue(forKey: requestID)?.resume(returning: .timedOut)
            }
        }
    }

    /// 打开原生触摸。先不带密码问一次，回 `needsPassword` 再带上密码。登录和等系统就绪要几秒。
    /// 等的时候流换了（重连、关掉）返回 nil。
    func openNativeTouch(password: String?) async -> RemoteNativeTouchResult.Outcome? {
        guard let attachment, client.supportsNativeTouch, canControl, windowID == nil else { return .notAllowed }
        let requestID = UUID()
        attachment.link.send(RemoteMessage(.desktopNativeTouch, channel: attachment.channel, payload: RemoteJSON.encode(
            RemoteNativeTouchRequest(requestID: requestID, password: password))))
        return await withCheckedContinuation { continuation in
            nativeTouchWaiters[requestID] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                self?.nativeTouchWaiters.removeValue(forKey: requestID)?.resume(returning: .failed)
            }
        }
    }

    func sendTouches(_ frame: RemoteTouchFrame) {
        guard usesNativeTouch, let attachment else { return }
        attachment.link.send(RemoteMessage(.desktopTouches, channel: attachment.channel, payload: frame.encoded()))
    }

    /// 开 / 关帘幕（手机顶栏手动控制）。
    func setCurtain(_ on: Bool) {
        // 2026-12-11：解锁后帘幕关不掉、重连才关得上，Mac 那边一条请求都没收到；记下手机这头发没发、发在哪条通道上。
        guard let attachment, supportsUnlock, !watchOnly else {
            AppLogger.notice("远程桌面：没发\(on ? "开" : "关")帘幕请求（通道 \(self.attachment.map { String($0.channel) } ?? "无")，"
                             + "支持解锁 \(self.supportsUnlock)，旁观 \(self.watchOnly)）", category: RemoteLog.category)
            return
        }
        AppLogger.notice("远程桌面：发\(on ? "开" : "关")帘幕请求（通道 \(attachment.channel)，状态 \(String(describing: self.state))，"
                         + "上次推来的锁屏 \(self.screen.locked) 帘幕 \(self.screen.curtained)）", category: RemoteLog.category)
        let request = RemoteDesktopCurtainRequest(on: on)
        let link = attachment.link
        link.send(RemoteMessage(.desktopCurtain, channel: attachment.channel, payload: RemoteJSON.encode(request))) { error in
            // 链路接走这条请求时才回调（被链路排队的闸门拦着时一直不回）：两条日志之间隔多久，就是它在手机上排了多久。
            AppLogger.notice("远程桌面：\(on ? "开" : "关")帘幕请求已交给网络\(error.map { "（出错：\($0.localizedDescription)）" } ?? "")",
                             category: RemoteLog.category)
        }
        link.queue.async {
            guard let state = link.linkFlowState else { return }
            AppLogger.notice("远程桌面：帘幕请求排队时链路在途 \(state.inPipe) B / 预算 \(state.budget) B，排着 \(state.queued) B，"
                             + "最小往返 \(state.roundTripNanos.map { "\($0 / 1_000_000) ms" } ?? "—")", category: RemoteLog.category)
        }
    }

    /// 回应 Mac 屏上的系统验证框：`fill` 让 Mac 改用密码、填入登录密码并确认；`cancel` 取消那个框。
    /// 密码来自本机（钥匙串或刚输入的），只经加密信道发一次。
    func answerAuthPrompt(_ prompt: RemoteDesktopAuthPrompt, action: RemoteDesktopAuthPromptRequest.Action,
                          password: String? = nil) async -> RemoteDesktopAuthPromptResult.Outcome {
        guard let attachment, supportsAuthPrompt, !watchOnly else { return .notAllowed }
        let requestID = UUID()
        let request = RemoteDesktopAuthPromptRequest(requestID: requestID, promptID: prompt.id, action: action,
                                                     password: action == .fill ? password : nil)
        attachment.link.send(RemoteMessage(.desktopAuthPrompt, channel: attachment.channel,
                                           payload: RemoteJSON.encode(request)))
        return await withCheckedContinuation { continuation in
            authPromptWaiters[requestID] = continuation
            // Mac 要切前台、改用密码、打字，再等框关掉（约 4 秒），留出链路余量；超时当失败处理。
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.authPromptWaiters.removeValue(forKey: requestID)?.resume(returning: .timedOut)
            }
        }
    }

    func unlockResultArrived(_ result: RemoteDesktopUnlockResult) {
        unlockWaiters.removeValue(forKey: result.requestID)?.resume(returning: result.outcome)
    }
}
