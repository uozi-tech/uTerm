import Foundation

/// 各台主控端登录着的原生触摸通道，由 `RemoteHostServer` 持有。
///
/// 通道比桌面流活得久一点：手机转屏、断网重连都会换一条流，这时不该再向用户要一次密码。
@MainActor
final class RemoteNativeTouchHost {
    static let linger: Duration = .seconds(600)
    /// 连着输错这么多次就不再试，免得被当成试密码的口子。重启远控后重新算。
    static let maxFailures = 5

    private struct Entry {
        let sink: any RemoteNativeTouchSink
        let token: UUID
        var expiry: Task<Void, Never>?
    }

    private var entries: [UUID: Entry] = [:]
    private var failures: [UUID: Int] = [:]
    /// 通道自己断了（用户关了屏幕共享、系统踢掉）。
    var onLost: ((_ peer: UUID) -> Void)?

    func sink(for peer: UUID) -> (any RemoteNativeTouchSink)? { entries[peer]?.sink }

    func open(peer: UUID, password: String?,
              using opener: @MainActor (_ password: String?, _ onClosed: @escaping @Sendable () -> Void) async -> RemoteNativeTouchOpening)
        async -> RemoteNativeTouchResult.Outcome {
        if entries[peer] != nil {
            entries[peer]?.expiry?.cancel()
            entries[peer]?.expiry = nil
            return .ready
        }
        guard failures[peer, default: 0] < Self.maxFailures else { return .notAllowed }
        let token = UUID()
        let opening = await opener(password) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.lost(peer: peer, token: token) } }
        }
        switch opening {
        case .failed(let outcome):
            if outcome == .rejected { failures[peer, default: 0] += 1 }
            return outcome
        case .opened(let sink):
            failures[peer] = nil
            entries[peer]?.sink.close()
            entries[peer] = Entry(sink: sink, token: token)
            return .ready
        }
    }

    /// 这台主控端没有流在用了：先抬起所有手指，过一阵还没人用就断开。
    func idle(peer: UUID, linger: Duration = linger) {
        guard let entry = entries[peer] else { return }
        entry.sink.releaseAll()
        entry.expiry?.cancel()
        entries[peer]?.expiry = Task { [weak self] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled else { return }
            self?.close(peer: peer)
        }
    }

    func close(peer: UUID) {
        guard let entry = entries.removeValue(forKey: peer) else { return }
        entry.expiry?.cancel()
        entry.sink.close()
    }

    func closeAll() {
        for peer in Array(entries.keys) { close(peer: peer) }
    }

    private func lost(peer: UUID, token: UUID) {
        guard let entry = entries[peer], entry.token == token else { return }
        entry.expiry?.cancel()
        entries[peer] = nil
        onLost?(peer)
    }
}

extension RemoteHostConnection {
    func openNativeTouch(requestID: UUID, password: String?, channel: UInt32) {
        guard peerSupportsNativeTouch else { return }
        func reply(_ outcome: RemoteNativeTouchResult.Outcome) {
            AppLogger.notice("远程桌面：\(self.peerName) 打开原生触摸：\(outcome.rawValue)", category: RemoteLog.category)
            link.send(RemoteMessage(.desktopNativeTouchResult, channel: channel, payload: RemoteJSON.encode(
                RemoteNativeTouchResult(requestID: requestID, outcome: outcome))))
        }
        guard let slot = desktops[channel], slot.canControl, slot.windowID == nil, !nativeTouchOpening, !isProviderSession,
              let peer = peerID else { return reply(.notAllowed) }
        guard let opener = server.desktopEnvironment.openNativeTouch else { return reply(.unsupported) }
        nativeTouchOpening = true
        Task {
            let outcome = await server.nativeTouch.open(peer: peer, password: password, using: opener)
            nativeTouchOpening = false
            guard !isClosed, let slot = desktops[channel] else {
                if outcome == .ready { server.nativeTouchIdle(peer: peer) }
                return
            }
            if outcome == .ready, let sink = server.nativeTouch.sink(for: peer) {
                nativeTouchChannels.insert(channel)
                desktopRoute.setTouch(sink, display: slot.displayID, channel: channel)
            }
            reply(outcome)
        }
    }

    func releaseNativeTouch(channel: UInt32) {
        desktopRoute.setTouch(nil, display: 0, channel: channel)
        guard nativeTouchChannels.remove(channel) != nil, let peerID else { return }
        server.nativeTouchIdle(peer: peerID)
    }

    /// 登录的通道断了：告诉主控端退回原来的触摸屏模式。
    func nativeTouchLost() {
        for channel in nativeTouchChannels {
            desktopRoute.setTouch(nil, display: 0, channel: channel)
            link.send(RemoteMessage(.desktopNativeTouchResult, channel: channel, payload: RemoteJSON.encode(
                RemoteNativeTouchResult(requestID: nil, outcome: .failed))))
        }
        nativeTouchChannels.removeAll()
    }
}

extension RemoteHostServer {
    /// 同一台主控端还有别的流在用就留着。
    func nativeTouchIdle(peer: UUID) {
        guard !connections.values.contains(where: { $0.peerID == peer && !$0.nativeTouchChannels.isEmpty }) else { return }
        nativeTouch.idle(peer: peer)
    }
}
