import CoreVideo
import Foundation

/// 接入一个终端后，接收它的输出与关闭事件。回调在连接队列上直接触发，不经主线程。
nonisolated final class RemoteChannelSink: @unchecked Sendable {
    let onOutput: @Sendable (Data) -> Void
    /// 终端画面的整屏快照的一段（`terminalSnapshot`）。终端通道用；桌面通道不用。
    let onSnapshot: (@Sendable (_ piece: Data, _ isFirst: Bool, _ isLast: Bool) -> Void)?
    /// `sessionEnded` = Mac 明确结束了这个终端（关闭 / 断开 / 被别的设备接管）；
    /// false = 只是连接断了，可以重连再接入。
    let onClosed: @Sendable (_ reason: String, _ sessionEnded: Bool) -> Void
    /// 桌面通道的视频帧、光标与剪贴板（`desktopFrame` / `desktopCursor` / `desktopClipboard`）原样交给它，连同它来自的那条连接
    ///（接收端要在同一条连接上回确认，而这时开流的调用可能还没返回）。终端通道不用。
    let onMessage: (@Sendable (RemoteMessage, RemoteLink) -> Void)?
    /// 雷电 RDMA 零编码数据面收到的原始 `IOSurface` 像素帧：跳过硬解直接送入显示管线。
    let onRawFrame: (@Sendable (CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void)?

    init(onOutput: @escaping @Sendable (Data) -> Void,
         onSnapshot: (@Sendable (_ piece: Data, _ isFirst: Bool, _ isLast: Bool) -> Void)? = nil,
         onClosed: @escaping @Sendable (_ reason: String, _ sessionEnded: Bool) -> Void,
         onMessage: (@Sendable (RemoteMessage, RemoteLink) -> Void)? = nil,
         onRawFrame: (@Sendable (CVPixelBuffer, RemoteRDMAFrameMetadata) -> Void)? = nil) {
        self.onOutput = onOutput
        self.onSnapshot = onSnapshot
        self.onClosed = onClosed
        self.onMessage = onMessage
        self.onRawFrame = onRawFrame
    }
}

/// 拨公网时交给 `RemoteMacClient.InternetDialer` 的东西。
nonisolated struct RemoteDialContext: Sendable {
    /// 还没用掉的邀请令牌：带着它打招呼，还不认识本机的被控端才肯回应（见 `RemoteInvitationSignal`）。
    var pairingToken: Data?
    /// 这次建连的时间线，拨号的每一步记进去。
    var trace: RemoteConnectTrace
}

/// 一次接入：往哪条连接、哪个通道发输入与尺寸。
nonisolated struct RemoteAttachment: Sendable {
    let link: RemoteLink
    let channel: UInt32
}

nonisolated enum RemoteAttachError: LocalizedError {
    /// Mac 拒绝接入（终端已关闭等），重试也没用。
    case rejected(String)
    /// 连不上 Mac（睡着了、Wi-Fi 断了、uTerm 正在重启），过一会儿可能就好了。
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let message), .unreachable(let message): return message
        }
    }
}

/// 通道表：连接队列上查（转发输出），主线程上增删。
///
/// 接入时先按会话 ID 登记接收方；收到 `attached` 的那一刻就在连接队列上把通道号绑上去。
/// 数据流里 `attached` 总在快照之前，在队列上同步绑定才不会丢掉第一帧。
nonisolated final class RemoteChannelTable: @unchecked Sendable {
    private struct EarlyRawFrame {
        let image: CVPixelBuffer
        let metadata: RemoteRDMAFrameMetadata
        let uptimeNanos: UInt64
    }

    private static let earlyRawFrameTTL: UInt64 = 1_500_000_000
    private static let maxEarlyRawChannels = 8

    private let lock = NSLock()
    private var pending: [UUID: RemoteChannelSink] = [:]
    private var sinks: [UInt32: RemoteChannelSink] = [:]
    /// 雷电 RDMA QP1 硬件通道比 TCP 控制通道 `.desktopStarted` 更快到达时暂存的首帧，
    /// 等 `bind(sessionID:channel:)` 绑定通道后立即回放，避免首帧被静默丢弃导致黑屏等待。
    private var earlyRawFrames: [UInt32: EarlyRawFrame] = [:]

    func expect(sessionID: UUID, sink: RemoteChannelSink) {
        lock.lock(); pending[sessionID] = sink; lock.unlock()
    }

    func bind(sessionID: UUID, channel: UInt32) {
        let boundSink: RemoteChannelSink?
        let early: EarlyRawFrame?
        lock.lock()
        if let sink = pending.removeValue(forKey: sessionID) {
            sinks[channel] = sink
            boundSink = sink
            early = earlyRawFrames.removeValue(forKey: channel)
        } else {
            boundSink = nil
            early = nil
        }
        lock.unlock()

        if let boundSink, let early,
           DispatchTime.now().uptimeNanoseconds &- early.uptimeNanos <= Self.earlyRawFrameTTL {
            boundSink.onRawFrame?(early.image, early.metadata)
        }
    }

    func deliverOrBufferRawFrame(channel: UInt32, image: CVPixelBuffer, metadata: RemoteRDMAFrameMetadata) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let sink = sinks[channel] {
            lock.unlock()
            sink.onRawFrame?(image, metadata)
            return
        }
        earlyRawFrames = earlyRawFrames.filter { now &- $0.value.uptimeNanos <= Self.earlyRawFrameTTL }
        if earlyRawFrames[channel] == nil, earlyRawFrames.count >= Self.maxEarlyRawChannels,
           let oldestKey = earlyRawFrames.min(by: { $0.value.uptimeNanos < $1.value.uptimeNanos })?.key {
            earlyRawFrames.removeValue(forKey: oldestKey)
        }
        earlyRawFrames[channel] = EarlyRawFrame(image: image, metadata: metadata, uptimeNanos: now)
        lock.unlock()
    }

    func cancel(sessionID: UUID) {
        lock.lock(); pending.removeValue(forKey: sessionID); lock.unlock()
    }

    func sink(_ channel: UInt32) -> RemoteChannelSink? {
        lock.lock(); defer { lock.unlock() }
        return sinks[channel]
    }

    func remove(_ channel: UInt32) -> RemoteChannelSink? {
        lock.lock(); defer { lock.unlock() }
        earlyRawFrames.removeValue(forKey: channel)
        return sinks.removeValue(forKey: channel)
    }

    func removeAll() -> [RemoteChannelSink] {
        lock.lock(); defer { lock.unlock() }
        let all = Array(sinks.values)
        sinks.removeAll()
        pending.removeAll()
        earlyRawFrames.removeAll()
        return all
    }
}
