import Foundation

/// 画面为什么停了、且不会自己恢复。界面按它给出文案；`detail` 是 Provider 给的补充文字。
nonisolated enum ProviderStopReason: Equatable, Sendable {
    /// 这台设备的授权没了，要重新授权。
    case needsAuthorization
    /// 这个目标或这个 Provider 需要更新的 uTerm。
    case needsNewerApp
    /// 目标不在了，或不再归这个 Provider 管，或这个账户没有权限了：刷新目录。
    case targetGone
    /// 已经有别处在看，路数满了。
    case busy
    /// Provider 一侧的组件要管理员处理。
    case needsAdmin
    /// 这个目标的画面现在采集不了。
    case captureUnavailable
    /// 两种编码 Provider 都编不出来。
    case noCodec
    /// 凭据续过之后仍被拒绝。
    case credentialRejected
    /// 重试过几次仍不行。
    case failed
}

/// 一路画面结束之后怎么办（协议 6.5 的那张表）。
nonisolated enum ProviderReconnect: Equatable, Sendable {
    case stop(ProviderStopReason)
    case now
    /// 先续凭据，再立即重连。
    case afterRenew
    case backoff
    /// 退避重连，但连续这样结束三次就停。
    case backoffLimited
    /// 暂停太久被关掉：等用户回来再连。
    case whenResumed
    /// 当前这种编码 Provider 编不出来：去掉它再连。
    case withoutCurrentCodec

    /// - Parameter credentialRetried: 上一次已经因为凭据被拒续过一回。
    static func after(closeCode: Int?, notice: ProviderStreamNotice?, credentialRetried: Bool) -> ProviderReconnect {
        switch closeCode {
        case 4400: return .stop(.failed)
        case 4401: return credentialRetried ? .stop(.credentialRejected) : .afterRenew
        case 4404, 4409: return .stop(.targetGone)
        case 4408:
            switch notice?.cause {
            case "lifetime": return .afterRenew
            case "paused": return .whenResumed
            default: return .backoff
            }
        case 4429: return .stop(.busy)
        case 4500: return notice?.helperCode == "encoder_unavailable" ? .withoutCurrentCodec : .backoff
        case 4502, 4503: return .backoff
        case 4510: return .stop(.needsAdmin)
        case 4511: return .stop(.captureUnavailable)
        case 1011: return .backoffLimited
        case 1001: return .now
        default: return .backoff
        }
    }
}

/// 从 1 秒起翻倍，封顶 30 秒；连上并收到一帧画面后清零。
nonisolated struct ProviderBackoff: Equatable, Sendable {
    private(set) var attempt = 0

    mutating func next() -> TimeInterval {
        defer { attempt += 1 }
        return min(30, pow(2, Double(min(attempt, 5))))
    }

    mutating func reset() { attempt = 0 }
}

nonisolated struct ProviderStreamOptions: Equatable, Sendable {
    /// 有序，Provider 用其中第一个自己编得出来的。这个客户端不解 JPEG，所以不列。
    var codecs: [RemoteVideoCodec] = [.hevc, .h264]
    /// 显示区域的设备像素。nil = 还没量出来，随后用 `resize` 补。
    var box: ProviderPixelSize?
    var maxFps = 60
    /// 0 = 取 Provider 的默认值。
    var bitrateBps = 0
}

nonisolated struct ProviderPixelSize: Equatable, Sendable {
    var width: Int
    var height: Int
}

nonisolated enum ProviderStreamEvent: Equatable, Sendable {
    case connecting
    /// 新的编码会话：尺寸或方向可能变了。
    case configured(ProviderStreamConfig)
    /// 这一路连接上的第一帧画面到了。
    case streaming
    case reconnecting(after: TimeInterval, notice: ProviderStreamNotice?)
    /// 暂停太久被 Provider 关掉，等 `setPaused(false)`。
    case waitingForResume
    case stopped(ProviderStopReason, notice: ProviderStreamNotice?)
    /// 最近量到的延迟，画面在放时约每秒一次。
    case measured(ProviderStreamMeasure)
    /// 统计帧里带回的宿主/虚拟机系统指标。
    case systemStats(RemoteSystemStats)
}

/// 画面的延迟读数：从 Provider 取到这一帧到这里解出来（要先用 `ping` 估出两边时钟的差，协议 6.2），
/// 以及到 Provider 的网络往返。
nonisolated struct ProviderStreamMeasure: Equatable, Sendable {
    var latency: RemoteDesktopLatency?
    var roundTripMillis: Int?
}

/// 用 `ping` / `pong` 估两边时钟的差，再把每帧的采集时刻换成端到端延迟。
///
/// 时钟差取最近几次里往返最短的那一次算出来的：往返越短，「对方盖时间戳的那一刻在往返正中」这个假设错得越少。
nonisolated struct ProviderLatencyMeter {
    private var sentAt: [Int: Double] = [:]
    private var nextID = 1
    /// 最近的几次往返（秒）与各自算出的时钟差（对方的时钟减本机的，秒）。
    private var samples: [(roundTrip: Double, offset: Double)] = []
    private var latencies: [Double] = []
    private var lastPing = -Double.infinity
    private var lastReport = -Double.infinity

    static let pingInterval = 2.0
    static let reportInterval = 1.0
    private static let sampleLimit = 8
    private static let latencyLimit = 240

    /// 该发一次 `ping` 了就返回它的 id，并记下发出的时刻。
    mutating func pingIfDue(now: Double) -> Int? {
        guard now - lastPing >= Self.pingInterval else { return nil }
        lastPing = now
        let id = nextID
        nextID += 1
        // 没等到 `pong` 的不留着：只认最近的两个。
        sentAt = sentAt.filter { $0.key >= id - 1 }
        sentAt[id] = now
        return id
    }

    mutating func pong(id: Int, serverMicros: UInt64, now: Double) {
        guard let sent = sentAt.removeValue(forKey: id), now >= sent else { return }
        let roundTrip = now - sent
        samples.append((roundTrip, Double(serverMicros) / 1e6 - (sent + roundTrip / 2)))
        if samples.count > Self.sampleLimit { samples.removeFirst(samples.count - Self.sampleLimit) }
    }

    /// 一帧解出来了。时钟差还没估出来时不记。
    mutating func frameShown(captureMicros: UInt64, now: Double) {
        guard captureMicros > 0, let best = samples.min(by: { $0.roundTrip < $1.roundTrip }) else { return }
        let latency = now + best.offset - Double(captureMicros) / 1e6
        // 时钟差估得再准也有几毫秒的误差：算出负数就当 0；大得离谱的是时钟跳了，不记。
        guard latency < 30 else { return }
        latencies.append(max(0, latency))
        if latencies.count > Self.latencyLimit { latencies.removeFirst(latencies.count - Self.latencyLimit) }
    }

    /// 到了该报的时候返回最近这一段的读数，并清空，下一段重新攒。
    mutating func reportIfDue(now: Double) -> ProviderStreamMeasure? {
        guard now - lastReport >= Self.reportInterval, !latencies.isEmpty else { return nil }
        lastReport = now
        let sorted = latencies.sorted()
        latencies.removeAll(keepingCapacity: true)
        func millis(_ fraction: Double) -> Int {
            Int((sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction + 0.5))] * 1000).rounded())
        }
        let roundTrip = samples.map(\.roundTrip).min().map { Int(($0 * 1000).rounded()) }
        return ProviderStreamMeasure(latency: RemoteDesktopLatency(p50Millis: millis(0.5), p95Millis: millis(0.95)),
                                     roundTripMillis: roundTrip)
    }
}

nonisolated protocol ProviderStreamSink: Sendable {
    func stream(_ event: ProviderStreamEvent) async
    /// 处理一帧（解码、送去显示）。返回 false = 没解出来，要一个关键帧。
    /// 返回之后这一帧才被确认，所以这里慢了，Provider 就少发：确认窗口就是这么起作用的。
    func stream(frame: ProviderVideoFrame) async -> Bool
}

/// `framed-ws-v1` 的客户端（协议第 6 节）：握手、确认、暂停、按关闭码决定重连。只管连接与消息，解码与显示归 `sink`。
actor ProviderScreenStream {
    private let lease: ProviderSessionLease
    private let opener: any ProviderChannelOpener
    private let sink: any ProviderStreamSink
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let clock: @Sendable () -> Date

    private var options: ProviderStreamOptions
    private var socket: (any ProviderSocket)?
    private var paused = false
    private var resumeWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastRefresh = Date.distantPast
    private var lastMessage = Date.distantPast
    private var isShutDown = false

    /// 10 秒没有收到任何消息就当连接已断（协议 6.4）。Provider 每秒有一条统计，正常时不会触发。
    static let silenceLimit: TimeInterval = 10

    /// - Parameters:
    ///   - lease: 只用来按期续（`setKeepingAlive`）；通道一律经 `opener` 开，走链路还是网关由它定。
    init(lease: ProviderSessionLease, opener: any ProviderChannelOpener,
         options: ProviderStreamOptions = .init(), sink: any ProviderStreamSink,
         clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.lease = lease
        self.opener = opener
        self.options = options
        self.sink = sink
        self.clock = clock
        self.sleep = sleep
    }

    // MARK: - 控制

    func setPaused(_ value: Bool) async {
        guard paused != value else { return }
        paused = value
        await lease.setKeepingAlive(!value)
        await sendControl(["t": value ? "pause" : "resume"])
        if !value {
            let waiters = resumeWaiters
            resumeWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    func resize(_ size: ProviderPixelSize) async {
        guard options.box != size else { return }
        options.box = size
        await sendControl(["t": "resize", "w": size.width, "h": size.height])
    }

    func setFrameRate(_ maxFps: Int) async {
        guard options.maxFps != maxFps else { return }
        options.maxFps = maxFps
        await sendControl(["t": "fps", "max": maxFps])
    }

    /// 刚有输入：让 Provider 立即取一帧，此后几秒里画面静止也照常取。至多每 100 毫秒发一条。
    func noteInput() async {
        let now = clock()
        guard now.timeIntervalSince(lastRefresh) >= 0.1 else { return }
        lastRefresh = now
        await sendControl(["t": "refresh"])
    }

    /// 停下：关掉连接，放开在等的人。`URLSessionWebSocketTask` 的读不理会任务取消，所以取消 `run()` 的任务之外
    /// 还要调它，`run()` 才回得来。
    func shutdown() {
        isShutDown = true
        socket?.close()
        let waiters = resumeWaiters
        resumeWaiters = []
        waiters.forEach { $0.resume() }
    }

    private var isOver: Bool { Task.isCancelled || isShutDown }

    private func sendControl(_ message: [String: Any]) async {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: message),
              data.count <= ProviderProtocol.maxControlBytes, let text = String(data: data, encoding: .utf8) else { return }
        try? await socket.send(text)
    }

    // MARK: - 主循环

    /// 连接、收帧、断了按规则重连，直到停下或任务被取消。取消时关掉连接；会话由调用方另行结束。
    func run() async {
        var backoff = ProviderBackoff()
        var credentialRetried = false
        var internalErrors = 0
        await lease.setKeepingAlive(!paused)
        defer { socket?.close() }

        while !isOver {
            guard !options.codecs.isEmpty else { return await stop(.noCodec, nil) }
            await sink.stream(.connecting)

            var closeCode: Int?
            var served = Served()
            do {
                let socket = try await opener.open(.screen)
                self.socket = socket
                served = await serve(socket)
                closeCode = served.closeCode
                socket.close()
                self.socket = nil
            } catch let error as ProviderError {
                // 打开或续会话失败。
                if let reason = Self.stopReason(for: error) { return await stop(reason, nil) }
                guard await wait(backoff.next(), notice: nil) else { return }
                continue
            } catch ProviderSocketError.handshake(let status) where status == 401 || status == 403 {
                closeCode = 4401
            } catch is CancellationError {
                return
            } catch {
                closeCode = nil
            }
            if isOver { return }
            if served.sawFrame {
                backoff.reset()
                credentialRetried = false
                internalErrors = 0
            }

            switch ProviderReconnect.after(closeCode: closeCode, notice: served.notice, credentialRetried: credentialRetried) {
            case .stop(let reason):
                return await stop(reason, served.notice)
            case .now:
                continue
            case .afterRenew:
                credentialRetried = closeCode == 4401
                do {
                    try await opener.renewCredential()
                } catch let error as ProviderError {
                    if let reason = Self.stopReason(for: error) { return await stop(reason, served.notice) }
                    guard await wait(backoff.next(), notice: served.notice) else { return }
                } catch {
                    return
                }
            case .backoffLimited:
                internalErrors += 1
                if internalErrors >= 3 { return await stop(.failed, served.notice) }
                guard await wait(backoff.next(), notice: served.notice) else { return }
            case .backoff:
                guard await wait(backoff.next(), notice: served.notice) else { return }
            case .whenResumed:
                await sink.stream(.waitingForResume)
                if paused, !isOver { await withCheckedContinuation { resumeWaiters.append($0) } }
            case .withoutCurrentCodec:
                options.codecs.removeAll { $0 == served.codec ?? options.codecs.first }
            }
        }
    }

    private func stop(_ reason: ProviderStopReason, _ notice: ProviderStreamNotice?) async {
        await lease.setKeepingAlive(false)
        await sink.stream(.stopped(reason, notice: notice))
    }

    /// 等一阵再连。被取消返回 false。
    private func wait(_ delay: TimeInterval, notice: ProviderStreamNotice?) async -> Bool {
        await sink.stream(.reconnecting(after: delay, notice: notice))
        do {
            try await sleep(delay)
            return !isOver
        } catch {
            return false
        }
    }

    /// 打开或续会话时的错误里，哪些不必再试。nil = 暂时性的，退避。
    static func stopReason(for error: ProviderError) -> ProviderStopReason? {
        switch error {
        case .needsAuthorization: return .needsAuthorization
        case .needsNewerApp: return .needsNewerApp
        case .rejected(_, "UNSUPPORTED_TRANSPORT", _, _): return .needsNewerApp
        case .rejected(_, "SESSION_LIMIT_REACHED", _, _): return .busy
        case .rejected(let status, _, _, _) where status == 403 || status == 404: return .targetGone
        case .malformed: return .failed
        case .canceled: return .failed
        default: return error.isTransient ? nil : .failed
        }
    }

    // MARK: - 一路连接

    private struct Served {
        var closeCode: Int?
        var notice: ProviderStreamNotice?
        var sawFrame = false
        var codec: RemoteVideoCodec?
    }

    private struct TextMessage: Decodable {
        var t: String?
        var code: String?
        var message: String?
        var cause: String?
        var helperCode: String?
    }

    private func serve(_ socket: any ProviderSocket) async -> Served {
        var served = Served()
        var start: [String: Any] = [
            "t": "start", "protocol": ProviderProtocol.version, "codecs": options.codecs.map(\.rawValue),
            "maxFps": options.maxFps,
        ]
        if let box = options.box { start["box"] = ["w": box.width, "h": box.height] }
        if options.bitrateBps > 0 { start["bitrateBps"] = options.bitrateBps }
        await sendControl(start)
        // 重连是一路新的流，Provider 不记得之前暂停过。
        if paused { await sendControl(["t": "pause"]) }

        lastMessage = clock()
        let watchdog = Task { [weak self, sleep] in
            while !Task.isCancelled {
                try? await sleep(2)
                guard let self, await self.isSilent() else { continue }
                socket.close()
                return
            }
        }
        defer { watchdog.cancel() }

        var config: ProviderStreamConfig?
        var epoch: UInt16 = 0
        var codec: RemoteVideoCodec?
        var parameterSets: [Data] = []
        var awaitingKeyframe = false
        // 一路连接一份：重连后对方可能换了机器，时钟差要重新估。
        var meter = ProviderLatencyMeter()

        while !isOver {
            let message: ProviderSocketMessage
            do {
                message = try await socket.receive()
            } catch ProviderSocketError.closed(let code) {
                served.closeCode = code
                return served
            } catch {
                return served
            }
            lastMessage = clock()

            switch message {
            case .text(let text):
                if let notice = try? JSONDecoder().decode(TextMessage.self, from: Data(text.utf8)), notice.t == "unavailable" {
                    served.notice = ProviderStreamNotice(code: notice.code, message: notice.message, cause: notice.cause,
                                                         helperCode: notice.helperCode)
                }
            case .binary(let data):
                guard let frame = try? ProviderFrame.parse(data) else { continue }
                switch frame {
                case .config(let newEpoch, let newConfig):
                    epoch = newEpoch
                    config = newConfig
                    codec = RemoteVideoCodec(rawValue: newConfig.codec)
                    served.codec = codec
                    parameterSets = []
                    if let codec, let record = newConfig.description.flatMap({ Data(base64Encoded: $0) }) {
                        parameterSets = (try? ProviderCodecRecord.parameterSets(codec: codec, record: record)) ?? []
                    }
                    await sink.stream(.configured(newConfig))
                case .video(let header, let payload):
                    // 上一个编码会话的帧在新 `config` 之后还可能到：解不了，但要确认，否则窗口被它们占着。
                    var decoded = false
                    if let config, let codec, header.epoch == epoch, !parameterSets.isEmpty,
                       header.isKeyframe || !awaitingKeyframe {
                        decoded = await sink.stream(frame: ProviderVideoFrame(
                            codec: codec, epoch: epoch, seq: header.seq, captureMicros: header.captureMicros,
                            isKeyframe: header.isKeyframe, codedWidth: config.codedWidth, codedHeight: config.codedHeight,
                            parameterSets: parameterSets, data: payload))
                    }
                    await sendControl(["t": "ack", "seq": Int(header.seq)])
                    if decoded {
                        awaitingKeyframe = false
                        if !served.sawFrame {
                            served.sawFrame = true
                            await sink.stream(.streaming)
                        }
                        // 有画面在放才量延迟：`ping` 跟着帧走，静止时不发。
                        let now = clock().timeIntervalSince1970
                        meter.frameShown(captureMicros: header.captureMicros, now: now)
                        if let id = meter.pingIfDue(now: now) { await sendControl(["t": "ping", "id": id]) }
                        if let measure = meter.reportIfDue(now: now) { await sink.stream(.measured(measure)) }
                    } else if header.epoch == epoch, !awaitingKeyframe {
                        awaitingKeyframe = true
                        await sendControl(["t": "key"])
                    }
                case .jpeg(let header, _):
                    await sendControl(["t": "ack", "seq": Int(header.seq)])
                case .error(let notice):
                    served.notice = served.notice ?? notice
                case .pong(let id, let serverMicros):
                    meter.pong(id: id, serverMicros: serverMicros, now: clock().timeIntervalSince1970)
                case .stats(let stats):
                    if let system = stats.system {
                        await sink.stream(.systemStats(system))
                    }
                case .hello, .unknown:
                    break
                }
            }
        }
        return served
    }

    private func isSilent() -> Bool {
        clock().timeIntervalSince(lastMessage) > Self.silenceLimit
    }
}
