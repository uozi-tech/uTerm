import AVFoundation
import CoreGraphics
import Foundation
import Observation

/// 把画面通道交来的帧解出来、送进显示层。画面通道一次只交一帧、等这里返回才确认下一帧，
/// 所以解码器（不是线程安全的）在这里不会被并发调用。
nonisolated final class ProviderVideoPipeline: ProviderStreamSink, @unchecked Sendable {
    private let lock = NSLock()
    private let decoder = RemoteVideoDecoder()
    private var renderer: RemoteDesktopRenderer?
    /// 显示层挂上来之前解好的最近一帧：画布一出现就有画面，不必等下一次变化。
    private var latest: CVPixelBuffer?
    private let onEvent: @Sendable (ProviderStreamEvent) async -> Void

    init(onEvent: @escaping @Sendable (ProviderStreamEvent) async -> Void) {
        self.onEvent = onEvent
    }

    /// 画布出现时挂上显示层，消失时传 nil。
    func attach(_ target: AVSampleBufferVideoRenderer?) {
        let pending = lock.withLock { () -> (RemoteDesktopRenderer, CVPixelBuffer)? in
            renderer = target.map(RemoteDesktopRenderer.init)
            guard let renderer, let latest else { return nil }
            return (renderer, latest)
        }
        if let (renderer, image) = pending { renderer.enqueue(image) }
    }

    func stream(_ event: ProviderStreamEvent) async {
        if case .configured = event {
            // 新的编码会话：尺寸可能变了，旧会话接不了新的参数集时由解码器自己重建。
            lock.withLock { latest = nil }
        }
        await onEvent(event)
    }

    func stream(frame: ProviderVideoFrame) async -> Bool {
        guard let image = try? decoder.decode(frame.decodable) else { return false }
        let renderer = lock.withLock { () -> RemoteDesktopRenderer? in
            latest = image
            return self.renderer
        }
        renderer?.enqueue(image)
        return true
    }
}

/// 一次查看：会话、画面、输入，以及界面要读的状态。两端的查看器都只和它打交道。
@MainActor @Observable
final class ProviderViewerModel {
    enum Phase: Equatable {
        case connecting
        case streaming
        /// 断了，正在等着重连。`detail` 是 Provider 给的原因。
        case reconnecting(detail: String?)
        /// 暂停太久被 Provider 关掉，回到前台后会重连。
        case suspended
        case stopped(ProviderStopReason, detail: String?)
    }

    let target: ProviderTarget

    private(set) var phase: Phase = .connecting
    /// 画面的像素尺寸。nil = 第一帧的配置还没到。
    private(set) var contentSize: CGSize?
    /// 目标自己的显示尺寸（点），换算滚动、摆放画布时用。
    private(set) var displaySize: CGSize?
    private(set) var input: ProviderInputState = .connecting
    /// 自动解锁没成时给用户看的一句话。
    private(set) var notice: String?

    private let lease: ProviderSessionLease
    private let stream: ProviderScreenStream
    private let channel: ProviderInputChannel?
    @ObservationIgnored private var pipeline: ProviderVideoPipeline!
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var unlockTried = false
    /// 正在等自动解锁的应答。界面读 `canControl` 时要跟着它变，所以不忽略观察。
    private var unlocking = false

    /// - Parameter broker: 这个目标所属账户的 `ProviderAccountClient`。
    init(target: ProviderTarget, broker: any ProviderSessionBroker,
         connector: any ProviderSocketConnector = ProviderURLSessionConnector(), options: ProviderStreamOptions = .init()) {
        self.target = target
        let wantsInput = target.acceptsInput
        lease = ProviderSessionLease(broker: broker, targetID: target.id, wantsInput: wantsInput)
        // 两个通道的回调都要回到这个对象上，而它们在 init 里才建出来：先放一个转发口，建好之后再接上。
        let relay = Relay()
        let pipeline = ProviderVideoPipeline { event in await relay.event?(event) }
        self.pipeline = pipeline
        stream = ProviderScreenStream(lease: lease, connector: connector, options: options, sink: pipeline)
        channel = wantsInput ? ProviderInputChannel(lease: lease, connector: connector) { state in await relay.input?(state) } : nil
        if !wantsInput { input = .viewOnly }
        relay.event = { [weak self] event in await self?.handle(event) }
        relay.input = { [weak self] state in await self?.handle(state) }
    }

    private final class Relay: @unchecked Sendable {
        var event: (@Sendable (ProviderStreamEvent) async -> Void)?
        var input: (@Sendable (ProviderInputState) async -> Void)?
    }

    /// 输入现在发得出去。
    var canControl: Bool {
        if case .ready = input { return phase == .streaming && !unlocking }
        return false
    }

    var profile: ProviderInputProfile? {
        if case .ready(let profile, _) = input { return profile }
        return target.knownKind == .iosVM ? .touch : .pointer
    }

    func start() {
        guard !started, !closed else { return }
        started = true
        tasks.append(Task { [stream] in await stream.run() })
        if let channel { tasks.append(Task { await channel.run() }) }
    }

    /// 关闭查看器：放开按着的键，停下两个通道，结束会话。
    func close() {
        guard !closed else { return }
        closed = true
        channel?.send(.release)
        let tasks = tasks
        self.tasks = []
        pipeline.attach(nil)
        Task { [stream, channel, lease] in
            // 留一拍让上面那条 `release` 发出去；连接断开时 Provider 自己也会放开。
            try? await Task.sleep(for: .milliseconds(80))
            await stream.shutdown()
            await channel?.shutdown()
            tasks.forEach { $0.cancel() }
            await lease.end()
        }
    }

    func attach(_ renderer: AVSampleBufferVideoRenderer?) {
        pipeline.attach(renderer)
    }

    /// 退到后台、窗口最小化时暂停；暂停期间不续会话，Provider 因此知道没人在看。
    func setPaused(_ paused: Bool) {
        if paused { channel?.send(.release) }
        Task { [stream] in await stream.setPaused(paused) }
    }

    /// 画布的大小（设备像素）。Provider 按它缩放输出，不放大。
    func setViewport(pixels size: CGSize) {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard width >= 16, height >= 16 else { return }
        Task { [stream] in await stream.resize(ProviderPixelSize(width: min(width, 8192), height: min(height, 8192))) }
    }

    func setFrameRate(_ maxFps: Int) {
        Task { [stream] in await stream.setFrameRate(max(1, min(120, maxFps))) }
    }

    // MARK: - 输入

    func send(_ message: ProviderInputMessage) {
        guard let channel, canControl || message == .release else { return }
        channel.send(message)
        Task { [stream] in await stream.noteInput() }
    }

    /// 一个物理键。两端的键盘事件都先归成 macOS 的虚拟键码（`RemoteKeyMap`）。
    func sendKey(virtualKey: UInt16, down: Bool) {
        guard let code = ProviderKeyCode.code(forVirtualKey: virtualKey) else { return }
        send(.key(code: code, down: down))
    }

    /// 把一段文字送过去：`touch` 档直接输入；`pointer` 档放进对方的剪贴板，再按一次 ⌘V。
    func paste(_ text: String) {
        guard !text.isEmpty else { return }
        switch profile {
        case .touch:
            guard target.has(.text), text.utf8.count <= ProviderInputMessage.maxTextBytes else { return }
            send(.text(text))
        default:
            guard target.has(.clipboard), text.utf8.count <= ProviderInputMessage.maxClipboardBytes else { return }
            send(.clipboard(text))
            send(.key(code: "MetaLeft", down: true))
            send(.key(code: "KeyV", down: true))
            send(.key(code: "KeyV", down: false))
            send(.key(code: "MetaLeft", down: false))
        }
    }

    func releaseAll() {
        channel?.send(.release)
    }

    // MARK: - 事件

    private func handle(_ event: ProviderStreamEvent) {
        guard !closed else { return }
        switch event {
        case .connecting:
            if phase != .streaming { phase = .connecting }
        case .configured(let config):
            let size = CGSize(width: config.codedWidth, height: config.codedHeight)
            if let contentSize, contentSize != size {
                // 目标转了向或换了显示模式：按着的触摸在新画面上已经对不上位置。
                channel?.send(.release)
            }
            contentSize = size
            displaySize = config.displaySize
        case .streaming:
            phase = .streaming
            unlockIfNeeded()
        case .reconnecting(_, let notice):
            phase = .reconnecting(detail: notice?.message)
        case .waitingForResume:
            phase = .suspended
        case .stopped(let reason, let notice):
            phase = .stopped(reason, detail: notice?.message)
            Task { [channel] in await channel?.shutdown() }
        }
    }

    private func handle(_ state: ProviderInputState) {
        guard !closed else { return }
        input = state
    }

    /// 第一帧到了之后试一次自动解锁（协议 5.4）。等应答期间不发输入，至多 10 秒。
    private func unlockIfNeeded() {
        guard !unlockTried, target.has(.unlock), target.canControl else { return }
        unlockTried = true
        unlocking = true
        Task { [weak self, lease] in
            let result = await withTaskGroup(of: ProviderUnlockResult?.self) { group in
                group.addTask { try? await lease.unlock() }
                group.addTask {
                    try? await Task.sleep(for: .seconds(10))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            guard let self else { return }
            self.unlocking = false
            if let result { self.notice = ProviderCopy.unlock(result) }
        }
    }

    func dismissNotice() {
        notice = nil
    }
}
