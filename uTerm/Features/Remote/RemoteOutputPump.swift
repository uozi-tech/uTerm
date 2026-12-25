import Foundation

/// 把镜像订阅者的积压搬上网：合并、加密、发送，全在连接队列上做。
///
/// 每次最多取 `maxOutputChunkBytes`，各通道轮流取；网络栈里在途的字节超过上限就停手，
/// 等 `onWritable` 再继续。停手期间积压留在订阅者那里，超过它的上限就会被换成快照。
nonisolated final class RemoteOutputPump: @unchecked Sendable {
    /// 发出了输出（连接队列上，最多 30 秒一次，防睡眠策略用）。在 `RemoteHostConnection.init` 里设一次，之后只读。
    var onOutputSent: (@Sendable () -> Void)?
    /// 只在 `link.queue` 上读写。
    private var lastOutputNote: DispatchTime?
    private let link: RemoteLink
    /// 只在 `link.queue` 上读写。
    private var subscribers: [(channel: UInt32, subscriber: any RemoteTerminalFeed)] = []
    private var cursor = 0

    init(link: RemoteLink) {
        self.link = link
    }

    func add(channel: UInt32, feed: any RemoteTerminalFeed) {
        link.queue.async {
            self.subscribers.append((channel, feed))
            // 订阅时生成的快照可能已经在等着了，而它的唤醒早于这里的登记。
            self.drainOnQueue()
        }
    }

    func remove(channel: UInt32) {
        link.queue.async {
            self.subscribers.removeAll { $0.channel == channel }
        }
    }

    func requestDrain() {
        link.queue.async { self.drainOnQueue() }
    }

    private func noteOutputSent() {
        let now = DispatchTime.now()
        if let lastOutputNote, now < lastOutputNote + 30 { return }
        lastOutputNote = now
        onOutputSent?()
    }

    func drainOnQueue() {
        dispatchPrecondition(condition: .onQueue(link.queue))
        guard !subscribers.isEmpty else { return }
        while link.canSendMore {
            var sentAny = false
            defer { if sentAny { noteOutputSent() } }
            for offset in 0..<subscribers.count {
                let index = (cursor + offset) % subscribers.count
                let (channel, subscriber) = subscribers[index]
                guard let chunk = subscriber.take(maxBytes: RemoteConstants.maxOutputChunkBytes) else { continue }
                switch chunk {
                case .output(let bytes):
                    link.sendOnQueue(RemoteMessage(.output, channel: channel, payload: bytes))
                case .snapshot(let piece, let isFirst, let isLast):
                    link.sendOnQueue(RemoteMessage(.terminalSnapshot, channel: channel,
                                                   payload: RemoteTerminalSnapshotPiece.encode(piece, isFirst: isFirst, isLast: isLast)))
                }
                sentAny = true
                cursor = (index + 1) % subscribers.count
                if !link.canSendMore { return }
            }
            if !sentAny { return }
        }
    }
}

/// 一条连接是从哪条路进来的。
enum RemoteConnectionOrigin {
    case localNetwork
    case customAddress
    /// 经信令打过招呼才进来的公网连接：`peerID` 是打招呼的那台设备。
    case internet(peerID: UUID, keys: RemoteHandshakeKeys, path: RemoteLinkPath)
    /// 经本机 ProviderBridge 接进来的外部 Provider 会话（ICE 直连或 WebSocket 中继）。
    case providerBridge(path: RemoteLinkPath)

    var isInternet: Bool {
        if case .localNetwork = self { return false }
        return true
    }

    var handshakeKeys: RemoteHandshakeKeys? {
        if case .internet(_, let keys, _) = self { return keys }
        return nil
    }

    var path: RemoteLinkPath {
        switch self {
        case .localNetwork: return .localNetwork
        case .customAddress: return .customAddress
        case .internet(_, _, let path): return path
        case .providerBridge(let path): return path
        }
    }
}
