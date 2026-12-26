import Foundation
import Network

// MARK: - 桌面

extension RemoteMacClient {
    /// 这条连接此刻仍是客户端当前活跃的那一条。
    func isCurrentConnectedLink(_ candidate: RemoteLink) -> Bool {
        state == .connected && link === candidate
    }

    /// 开一条桌面流。返回 Mac 的回复：`info.failure != nil` 表示被拒（没开开关、没授权……），
    /// 此时没有通道可用。成功后视频帧与光标经 `sink.onMessage` 在连接队列上流入（第一帧是关键帧）。
    ///
    /// 调用前应已确认 `supportsDesktop`；这里再挡一次，老 Mac 收到桌面消息会断开整条连接。
    /// `prepareVideo`：这条连接能从数据报通道收视频时调用，要在开流之前挂好接收端（第一帧可能比回复先到）。
    func startDesktop(_ request: RemoteDesktopStartRequest, sink: RemoteChannelSink,
                      onConnected: (@MainActor () -> Void)? = nil,
                      prepareVideo: ((any RemoteVideoDatagramChannel, RemoteLink) -> Void)? = nil) async throws
        -> (attachment: RemoteAttachment, info: RemoteDesktopInfo) {
        await connect()
        guard state == .connected, let link else {
            throw connectionFailure
        }
        guard supportsDesktop else { throw RemoteDesktopError.macTooOld }
        onConnected?()
        await link.waitForCompanionVideo(limit: .milliseconds(120))
        // 等待伴随 UDP 探测或切回主线程期间，旧连接可能已经断开并跑完 `linkClosed`（2026-12-09 Duo 回前台复现）：
        // 不能再往旧连接发开流，也不能在 `linkClosed` 清空之后把等待塞进 `desktopWaiters`。
        guard self.link === link, state == .connected, !Task.isCancelled else {
            throw Task.isCancelled ? CancellationError() : RemoteProtocolError.closed
        }
        var request = request
        if let video = link.videoChannel, let prepareVideo {
            prepareVideo(video, link)
            request.videoDatagrams = true
        }
        let startRequest = request
        let requestID = startRequest.requestID
        table.expect(sessionID: requestID, sink: sink)
        let timeout = desktopReplyTimeout
        let timer = Task { [weak self, weak link] in
            guard (try? await RemoteAwakeClock.sleep(for: timeout)) != nil else { return }
            self?.desktopStartTimedOut(requestID: requestID, link: link)
        }
        defer { timer.cancel() }
        let (channel, info) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(UInt32, RemoteDesktopInfo), Error>) in
                guard self.link === link, self.state == .connected, !Task.isCancelled else {
                    self.table.cancel(sessionID: requestID)
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() : RemoteProtocolError.closed)
                    return
                }
                self.desktopWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.closed)
                self.desktopWaiters[requestID] = continuation
                link.send(RemoteMessage(.desktopStart, payload: RemoteJSON.encode(startRequest))) { [weak self] error in
                    guard let error else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, let waiter = self.desktopWaiters.removeValue(forKey: requestID) else { return }
                            self.table.cancel(sessionID: requestID)
                            waiter.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.desktopWaiters.removeValue(forKey: requestID) else { return }
                self.table.cancel(sessionID: requestID)
                waiter.resume(throwing: CancellationError())
            }
        }
        guard self.link === link, state == .connected else {
            if info.failure == nil { _ = table.remove(channel) }
            throw RemoteProtocolError.closed
        }
        return (RemoteAttachment(link: link, channel: channel), info)
    }

    /// Mac 一直没回桌面开流结果：断开这条连接触发重连，不在假死连接上一直挂着。
    private func desktopStartTimedOut(requestID: UUID, link: RemoteLink?) {
        guard desktopWaiters[requestID] != nil else { return }
        if let link, self.link === link {
            AppLogger.notice("远控：\(self.macName) \(RemoteConnectTrace.millis(self.desktopReplyTimeout) / 1000) 秒没回开流结果，"
                             + "断开重连", category: RemoteLog.category)
            link.close(RemoteProtocolError.timeout)
        } else if let waiter = desktopWaiters.removeValue(forKey: requestID) {
            table.cancel(sessionID: requestID)
            waiter.resume(throwing: RemoteProtocolError.timeout)
        }
    }

    func stopDesktop(_ attachment: RemoteAttachment) {
        attachment.link.send(RemoteMessage(.desktopStop, channel: attachment.channel))
        _ = table.remove(attachment.channel)
    }
}

nonisolated enum RemoteDesktopError: LocalizedError, Equatable {
    /// Mac 上的 uTerm 是 P1 的版本，不认桌面消息。
    case macTooOld

    var errorDescription: String? {
        switch self {
        case .macTooOld: return String(localized: "Mac 上的 uTerm 版本太旧，不支持远程桌面。请先更新。")
        }
    }
}

extension RemoteMacClient {
    /// 不连任何 Mac 的客户端。外部画面源的会话（`RemoteDesktopExternalSource`）要一个名字给界面用，
    /// 别的都是空的：没有能力位，也从不建连。
    static func standIn(name: String) -> RemoteMacClient {
        RemoteMacClient(macName: name, endpoint: .hostPort(host: .ipv4(.loopback), port: 9),
                        identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
    }
}
