import CoreVideo
import Foundation
import os

extension RemoteMacClient {
    // MARK: - 收消息

    /// 在连接队列上分发：终端字节直接交给通道的接收方；控制消息跳回主线程。
    nonisolated static func route(_ message: RemoteMessage, link: RemoteLink, table: RemoteChannelTable,
                                          client: RemoteMacClient?) {
        switch message.kind {
        case .output:
            table.sink(message.channel)?.onOutput(message.payload)
        case .terminalSnapshot:
            if let piece = RemoteTerminalSnapshotPiece.decode(message.payload) {
                table.sink(message.channel)?.onSnapshot?(piece.data, piece.isFirst, piece.isLast)
            }
        case .desktopFrame, .desktopCursor, .desktopClipboard, .desktopLatency, .desktopScreenState, .desktopUnlockResult,
             .desktopCursorImage, .desktopAudioFormat, .desktopAudioFrame, .desktopGeometry, .desktopMenuSnapshot, .desktopAuthPromptResult,
             .desktopPopupOverlay:
            table.sink(message.channel)?.onMessage?(message, link)
        case .desktopStarted:
            // 同 `attached`：在队列上先绑定通道，紧随其后的第一帧（关键帧）才不会丢。
            if let info = try? RemoteJSON.decode(RemoteDesktopInfo.self, from: message.payload), info.failure == nil {
                table.bind(sessionID: info.requestID, channel: message.channel)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        case .closed:
            table.remove(message.channel)?.onClosed(String(decoding: message.payload, as: UTF8.self), true)
        case .attached:
            if let result = try? RemoteJSON.decode(RemoteAttachResult.self, from: message.payload), result.error == nil {
                table.bind(sessionID: result.sessionID, channel: message.channel)
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        case .computerUseReply:
            // 一张截图几百 KB：拆帧在连接队列上做，主线程只认领等着它的那一次请求。
            guard let (reply, image) = try? RemoteComputerUseReplyFrame.decode(message.payload) else { return }
            let channel = message.channel
            DispatchQueue.main.async {
                MainActor.assumeIsolated { client?.receiveComputerUseReply(reply, image: image, channel: channel) }
            }
        case .fileReply:
            client?.fileWaiters.deliver(message.payload)
        case .desktopShare:
            // 清单可能有上万个名字：在连接队列上解。
            guard let share = try? RemoteShareMessage(decoding: message.payload) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.onShare?(share) } }
        case .fileRequest:
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleSharedFileRequest(message.payload, link: link) } }
        #if os(macOS)
        case .screenBridgeDrag where RemoteScreenBridgeRelayWire.isRelay(message.payload):
            client?.screenBridgeRelay.withLock { $0 }?.receive(message.payload)
        case .screenBridgeDrag:
            client?.screenBridgePeek.withLock { $0 }?.receive(message.payload)
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        case .rdmaWake:
            if let wake = try? RemoteJSON.decode(RemoteRDMAWake.self, from: message.payload) {
                client?.handleRDMAWakeOnQueue(wake)
            }
        #endif
        case .pong:
            let precise = link.latestRoundTrip.map { $0 * 1000 }
            let millis = precise.map { Int($0.rounded()) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if client?.roundTripMillis != millis { client?.roundTripMillis = millis }
                    client?.finishPong(token: nil, millis: precise)
                }
            }
        default:
            DispatchQueue.main.async { MainActor.assumeIsolated { client?.handleControl(message) } }
        }
    }

    /// 标签名变化时列表每秒都可能来一次。id 没变就不写 `listedSessionIDs`，不让跟随逻辑白跑。
    func receiveSessions(_ list: [RemoteSessionInfo]) {
        if sessions != list { sessions = list }
        let ids = list.map(\.id)
        if listedSessionIDs != ids {
            listedSessionIDs = ids
            programStatusBook.retain(Set(ids))
        }
    }

    private func handleControl(_ message: RemoteMessage) {
        switch message.kind {
        case .pairing:
            if let raw = message.payload.first, let pairing = RemotePairingState(rawValue: raw) {
                handlePairing(pairing)
            }
        case .relayConfig:
            if let config = RemoteRelayConfig(importing: message.payload) { onRelayConfig?(config) }
        case .sessions:
            if let list = try? RemoteJSON.decode([RemoteSessionInfo].self, from: message.payload) {
                receiveSessions(list)
            }
        case .attached:
            guard let result = try? RemoteJSON.decode(RemoteAttachResult.self, from: message.payload),
                  let waiter = attachWaiters.removeValue(forKey: result.sessionID)?.continuation else { return }
            if let error = result.error {
                table.cancel(sessionID: result.sessionID)
                // 暂时的失败（Mac 上的 uTerm 正在重启）不能当成会话结束：标签照常退避重试，App 回来就接上。
                waiter.resume(throwing: result.retryable == true ? RemoteAttachError.unreachable(error)
                                                                 : RemoteAttachError.rejected(error))
            } else {
                waiter.resume(returning: message.channel)
            }
        case .desktopStarted:
            guard let info = try? RemoteJSON.decode(RemoteDesktopInfo.self, from: message.payload),
                  let waiter = desktopWaiters.removeValue(forKey: info.requestID) else { return }
            if info.failure != nil { table.cancel(sessionID: info.requestID) }
            waiter.resume(returning: (message.channel, info))
        case .localShellOpened:
            guard let result = try? RemoteJSON.decode(RemoteOpenLocalShellResult.self, from: message.payload),
                  let waiter = localShellWaiters.removeValue(forKey: result.requestID) else { return }
            if let sessionID = result.sessionID {
                waiter.resume(returning: sessionID)
            } else {
                waiter.resume(throwing: RemoteAttachError.rejected(result.error ?? String(localized: "Mac 无法打开本机终端")))
            }
        case .localWorkspaces:
            guard let workspaces = try? RemoteJSON.decode(RemoteLocalWorkspaces.self, from: message.payload),
                  let waiter = workspaceWaiters.removeValue(forKey: workspaces.requestID) else { return }
            waiter.resume(returning: workspaces)
        case .programStatus:
            if let update = try? RemoteJSON.decode(RemoteProgramStatusUpdate.self, from: message.payload) {
                receiveProgramStatus(update)
            }
        case .codeTabs:
            if let update = try? RemoteJSON.decode(RemoteCodeTabsUpdate.self, from: message.payload) {
                receiveCodeTabs(update)
            }
        case .codeTabActionResult:
            guard let result = try? RemoteJSON.decode(RemoteCodeTabActionResult.self, from: message.payload) else { return }
            receiveCodeTabActionResult(result)
        case .consoles:
            if let update = try? RemoteJSON.decode(RemoteConsolesUpdate.self, from: message.payload) {
                receiveConsoles(update)
            }
        case .agentReply:
            guard let reply = try? RemoteJSON.decode(RemoteAgentReply.self, from: message.payload) else { return }
            receiveAgentReply(reply)
        case .consoleReply:
            guard let reply = try? RemoteJSON.decode(RemoteConsoleReply.self, from: message.payload) else { return }
            receiveConsoleReply(reply)
        case .terminalImageResult:
            guard let result = try? RemoteJSON.decode(RemoteTerminalImageResult.self, from: message.payload),
                  let waiter = imageWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .vouchResult:
            guard let result = try? RemoteJSON.decode(RemoteVouchResult.self, from: message.payload),
                  let waiter = vouchWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .desktopWindowList:
            guard let list = try? RemoteJSON.decode(RemoteDesktopWindowList.self, from: message.payload),
                  let waiter = windowListWaiters.removeValue(forKey: list.requestID) else { return }
            waiter.resume(returning: list)
        case .desktopAppList:
            guard let list = try? RemoteJSON.decode(RemoteDesktopAppList.self, from: message.payload),
                  let waiter = appListWaiters.removeValue(forKey: list.requestID) else { return }
            waiter.resume(returning: list)
        case .desktopAppLaunchResult:
            guard let result = try? RemoteJSON.decode(RemoteDesktopAppLaunchResult.self, from: message.payload),
                  let waiter = appLaunchWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .desktopWindowTopology:
            guard let update = try? RemoteJSON.decode(RemoteDesktopWindowTopologyUpdate.self, from: message.payload) else { return }
            onWindowTopologyUpdate?(update)
        case .systemStats:
            guard let stats = try? RemoteJSON.decode(RemoteSystemStats.self, from: message.payload) else { return }
            systemStats.receive(stats)
        case .revokeSiblingResult:
            guard let result = try? RemoteJSON.decode(RemoteSiblingRevokeResult.self, from: message.payload),
                  let waiter = revokeWaiters.removeValue(forKey: result.requestID) else { return }
            waiter.resume(returning: result)
        case .computerUseOpened:
            guard let info = try? RemoteJSON.decode(RemoteComputerUseInfo.self, from: message.payload) else { return }
            guard let waiter = computerUseOpenWaiters.removeValue(forKey: info.requestID) else {
                // 等的那一方已经超时走了，Mac 却开好了：关掉，别让它一直挂着指示条。
                if info.failure == nil, let link {
                    link.send(RemoteMessage(.computerUseClose, channel: message.channel,
                                            payload: RemoteJSON.encode(RemoteComputerUseClose(reason: .released))))
                }
                return
            }
            if info.failure == nil { computerUseChannels.insert(message.channel) }
            waiter.resume(returning: (message.channel, info))
        case .computerUseClose:
            let reason = (try? RemoteJSON.decode(RemoteComputerUseClose.self, from: message.payload))?.reason ?? .error
            endComputerUseChannel(message.channel, reason: reason)
        #if os(macOS)
        case .rdmaOffer:
            guard path != .relay, let link,
                  let offer = try? RemoteJSON.decode(RemoteRDMAOffer.self, from: message.payload) else { return }
            handleRDMAOffer(offer, link: link)
        case .rdmaReady:
            guard let link,
                  let ready = try? RemoteJSON.decode(RemoteRDMAReady.self, from: message.payload) else { return }
            currentRDMAReceiver()?.handleHostReady(ready, link: link)
        case .rdmaTeardown:
            guard let teardown = try? RemoteJSON.decode(RemoteRDMATeardown.self, from: message.payload) else { return }
            currentRDMAReceiver()?.handleTeardown(teardown)
        case .rdmaBulkReply:
            guard let reply = try? RemoteJSON.decode(RemoteRDMABulkReply.self, from: message.payload) else { return }
            rdmaBulkWaiters.removeValue(forKey: reply.requestID)?.resume(returning: reply)
        case .screenBridgeSync:
            guard supportsScreenBridge,
                  let sync = try? RemoteJSON.decode(RemoteScreenBridgeSync.self, from: message.payload).sanitized() else { return }
            onScreenBridgeSync?(sync)
        case .screenBridgeDrag:
            guard supportsScreenBridge,
                  let event = try? RemoteJSON.decode(RemoteScreenBridgeDragEvent.self, from: message.payload).sanitized() else { return }
            onScreenBridgeDrag?(event)
        #endif
        default:
            break
        }
    }

    #if os(macOS)
    private nonisolated func currentRDMAReceiver() -> RemoteRDMAReceiverChannel? {
        rdmaReceiverLock.withLock { rdmaReceiver }
    }

    private nonisolated func handleRDMAWakeOnQueue(_ wake: RemoteRDMAWake) {
        currentRDMAReceiver()?.handleWake(wake)
    }

    private func handleRDMAOffer(_ offer: RemoteRDMAOffer, link: RemoteLink) {
        guard let bridge = rdmaBridge else {
            link.send(RemoteMessage(.rdmaReady, payload: RemoteJSON.encode(
                RemoteRDMAReady(sessionID: offer.sessionID, accepted: false, reason: "rdma_bridge_disabled"))))
            return
        }
        closeRDMAReceiver()
        let table = self.table
        let receiver = RemoteRDMAReceiverChannel(
            bridge: bridge,
            peerDeviceID: knownDeviceID,
            onRawFrame: { channel, image, metadata in
                table.deliverOrBufferRawFrame(channel: channel, image: image, metadata: metadata)
            },
            onStateChange: { [weak self] active, gbps in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.isRDMAActive = active
                        self?.rdmaLinkGbps = gbps
                        if !active { self?.rdmaRoundTripMicros = nil }
                        self?.onRDMAStateChange?(active, gbps)
                    }
                }
            },
            onRTTMicros: { [weak self] micros in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.rdmaRoundTripMicros = micros
                    }
                }
            }
        )
        rdmaReceiverLock.withLock { rdmaReceiver = receiver }
        receiver.handleHostOffer(offer, link: link)
    }

    /// 经雷电 RDMA QP0 直发远程桌面输入事件（微秒级直达，绕过 Wi-Fi TCP 抖动）。
    @discardableResult
    nonisolated func sendRDMAInput(channel: UInt32, sequence: UInt32, payload: Data) -> Bool {
        currentRDMAReceiver()?.sendInput(channel: channel, sequence: sequence, payload: payload) ?? false
    }

    /// 上报本机 `CAMetalDisplayLink` 的 VBlank 相位给 RDMA 引擎，由 QP0 PING 同步至被控端。
    nonisolated func updateRDMAVBlank(targetNanos: UInt64, periodNanos: UInt32) {
        currentRDMAReceiver()?.updateVBlank(targetNanos: targetNanos, periodNanos: periodNanos)
    }

    func closeRDMAReceiver() {
        let old = rdmaReceiverLock.withLock { () -> RemoteRDMAReceiverChannel? in
            let current = rdmaReceiver
            rdmaReceiver = nil
            return current
        }
        old?.close()
    }

    /// 经雷电 RDMA QP2 直传下载大文件到 `localFD`。返回 `true` 表示已完成且 SHA-256 校验通过，`false` 退回 TCP。
    func rdmaDownloadFile(remotePath: String, localFD: Int32, offset: UInt64, length: UInt64) async -> Bool {
        guard state == .connected, link != nil,
              let receiver = currentRDMAReceiver(), receiver.isBulkActive else { return false }
        return await receiver.downloadFile(remotePath: remotePath, localFD: localFD, offset: offset, length: length) { [weak self] request in
            guard let self else { throw RemoteProtocolError.closed }
            return try await self.exchangeRDMABulk(request)
        }
    }

    /// 经雷电 RDMA QP2 直传上传 `localFD` 到远端 `remotePath`。返回 `true` 表示已完成且 SHA-256 校验通过，`false` 退回 TCP。
    func rdmaUploadFile(localFD: Int32, remotePath: String, offset: UInt64, length: UInt64) async -> Bool {
        guard state == .connected, link != nil,
              let receiver = currentRDMAReceiver(), receiver.isBulkActive else { return false }
        return await receiver.uploadFile(localFD: localFD, remotePath: remotePath, offset: offset, length: length) { [weak self] request in
            guard let self else { throw RemoteProtocolError.closed }
            return try await self.exchangeRDMABulk(request)
        }
    }

    private func exchangeRDMABulk(_ request: RemoteRDMABulkRequest) async throws -> RemoteRDMABulkReply {
        guard state == .connected, let link else { throw RemoteProtocolError.closed }
        return try await withCheckedThrowingContinuation { continuation in
            rdmaBulkWaiters[request.requestID] = continuation
            link.send(RemoteMessage(.rdmaBulkRequest, payload: RemoteJSON.encode(request)))
        }
    }
    #endif
}
