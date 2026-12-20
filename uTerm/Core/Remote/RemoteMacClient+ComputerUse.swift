import Foundation

// MARK: - 程序的屏幕会话（computer use）

/// 一个开着的屏幕会话：在哪条连接、哪个通道上，和 Mac 开会话时报的目标与能力。
nonisolated struct RemoteComputerUseHandle: Sendable {
    let link: RemoteLink
    let channel: UInt32
    let info: RemoteComputerUseInfo
}

nonisolated enum RemoteComputerUseClientError: LocalizedError, Equatable {
    /// Mac 上的 uTerm 不认得屏幕会话。
    case macTooOld
    /// Mac 拒绝了（没开远程桌面、没有屏幕录制授权、窗口没了……）。
    case openFailed(RemoteComputerUseInfo.Failure, String)
    /// 会话结束了（Mac 上点了停止、闲太久、主控端放掉了）。
    case closed(RemoteComputerUseClose.Reason)

    var errorDescription: String? {
        switch self {
        case .macTooOld:
            return String(localized: "那台 Mac 上的 uTerm 版本太旧，不支持程序操作屏幕。请先更新。")
        case .openFailed(_, let message):
            return message
        case .closed(let reason):
            switch reason {
            case .stoppedOnMac: return String(localized: "那台 Mac 上有人点了「停止」，结束了程序对屏幕的操作")
            case .idle: return String(localized: "屏幕会话闲置太久，已经结束")
            case .released, .targetGone, .error: return String(localized: "屏幕会话已经结束")
            }
        }
    }
}

extension RemoteMacClient {
    /// 那台 Mac 认得屏幕会话（老 Mac 收到 70 会断开整条连接）。
    var supportsComputerUse: Bool { macFeatures.contains(RemoteFeature.computerUse) }

    static let computerUseOpenTimeout: Duration = .seconds(20)

    /// 这个会话还开着（同一条连接、Mac 没关）。
    func isComputerUseOpen(_ handle: RemoteComputerUseHandle) -> Bool {
        handle.link === link && computerUseChannels.contains(handle.channel)
    }

    /// 开一个程序的屏幕会话。Mac 拒绝抛 `RemoteComputerUseClientError.openFailed`，老 Mac 抛 `.macTooOld`。
    func openComputerUse(_ request: RemoteComputerUseOpenRequest) async throws -> RemoteComputerUseHandle {
        await connect()
        guard state == .connected, let link else { throw connectionFailure }
        guard supportsComputerUse else { throw RemoteComputerUseClientError.macTooOld }
        let requestID = request.requestID
        let timeout = Self.computerUseOpenTimeout
        let (channel, info) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(UInt32, RemoteComputerUseInfo), Error>) in
            computerUseOpenWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.closed)
            computerUseOpenWaiters[requestID] = continuation
            link.send(RemoteMessage(.computerUseOpen, payload: RemoteJSON.encode(request)))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.computerUseOpenWaiters.removeValue(forKey: requestID)?.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        if let failure = info.failure {
            throw RemoteComputerUseClientError.openFailed(failure, info.message ?? String(localized: "Mac 拒绝了屏幕会话"))
        }
        return RemoteComputerUseHandle(link: link, channel: channel, info: info)
    }

    /// 发一条请求，等 Mac 的回复（连同截图字节）。会话已经结束抛 `RemoteComputerUseClientError.closed`。
    func performComputerUse(_ handle: RemoteComputerUseHandle, _ request: RemoteComputerUseRequest,
                            timeout: Duration) async throws -> (reply: RemoteComputerUseReply, image: Data?) {
        guard handle.link === link, computerUseChannels.contains(handle.channel) else {
            throw RemoteComputerUseClientError.closed(.targetGone)
        }
        let requestID = request.requestID
        let (reply, image) = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<(RemoteComputerUseReply, Data?), Error>) in
            computerUseWaiters[requestID] = (handle.channel, continuation)
            handle.link.send(RemoteMessage(.computerUseRequest, channel: handle.channel, payload: RemoteJSON.encode(request)))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.computerUseWaiters.removeValue(forKey: requestID)?.continuation.resume(throwing: RemoteProtocolError.timeout)
            }
        }
        return (reply, image)
    }

    /// 主控端放掉一个会话（Mac 上的指示条随之消失）。
    func closeComputerUse(_ handle: RemoteComputerUseHandle, reason: RemoteComputerUseClose.Reason) {
        guard computerUseChannels.remove(handle.channel) != nil else { return }
        if handle.link === link {
            handle.link.send(RemoteMessage(.computerUseClose, channel: handle.channel,
                                           payload: RemoteJSON.encode(RemoteComputerUseClose(reason: reason))))
        }
        failComputerUseWaiters(channel: handle.channel, reason: reason)
    }

    func receiveComputerUseReply(_ reply: RemoteComputerUseReply, image: Data?, channel: UInt32) {
        guard let waiter = computerUseWaiters[reply.requestID], waiter.channel == channel else { return }
        computerUseWaiters[reply.requestID] = nil
        waiter.continuation.resume(returning: (reply, image))
    }

    func endComputerUseChannel(_ channel: UInt32, reason: RemoteComputerUseClose.Reason) {
        guard computerUseChannels.remove(channel) != nil else { return }
        failComputerUseWaiters(channel: channel, reason: reason)
        onComputerUseClosed?(channel, reason)
    }

    private func failComputerUseWaiters(channel: UInt32, reason: RemoteComputerUseClose.Reason) {
        for (id, waiter) in computerUseWaiters where waiter.channel == channel {
            computerUseWaiters[id] = nil
            waiter.continuation.resume(throwing: RemoteComputerUseClientError.closed(reason))
        }
    }
}
