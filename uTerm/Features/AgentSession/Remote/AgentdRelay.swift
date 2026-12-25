import Foundation

/// Mac 这头：替远控设备接上 `agentd`，一台设备一条线、一个连接（97 / 98 号消息，`RemoteAgentLink.swift`）。
///
/// 设备说的是 `agentd` 自己的协议，但不是什么都放过去：只认会话用得到的几个请求和参数（能在这台 Mac 上起任意进程的
/// `mcpServers` 之类不在里面），bot 的会话不许动，续接之前照 Mac 自己的规矩查一遍有没有别处正写着。
@MainActor
final class AgentdRelay {
    /// 和外面打交道的几样；测试换成假的。
    struct Environment {
        var isAllowed: @MainActor () -> Bool
        var isAvailable: @MainActor () -> Bool
        /// App 自己的那一份：记账、占会话都在它那里。
        var host: AgentdHost
        var connect: AgentdHost.Connect
        /// 这个会话是不是正在终端里、别的程序里开着，或者是哪个 bot 的。
        var isOpenElsewhere: @MainActor (AgentHistoryTool, String) async -> Bool
        var listedSessions: @MainActor () -> [String]
        var pollWait: Duration = RemoteAgentLimits.pollWait
        var idleLimit: Duration = RemoteAgentLimits.idleLimit
    }

    /// 每个请求能带的参数。
    private static let methods: [String: Set<String>] = [
        "session.list": [], "session.get": ["sessionId"], "session.close": ["sessionId"],
        "session.new": ["provider", "directory", "model", "approvalMode", "dispatch"],
        "session.resume": ["provider", "directory", "model", "approvalMode", "dispatch", "nativeSessionId"],
        "models.list": ["provider"],
        "turn.send": ["sessionId", "prompt", "model", "approvalMode", "queue", "attachments"], "turn.cancel": ["sessionId", "clearQueue"],
        "turn.steer": ["sessionId", "prompt", "messageId", "attachments"], "queue.remove": ["sessionId", "messageId"],
        "attachment.add": ["attachmentId", "name", "size", "offset", "data"],
        "approval.respond": ["sessionId", "approvalId", "response"],
    ]
    private static let maxLinks = 16

    private let environment: Environment
    private var links: [UUID: Link] = [:]

    init(environment: Environment) { self.environment = environment }

    var linkCount: Int { links.count }

    func perform(_ request: RemoteAgentRequest) async -> RemoteAgentReply {
        guard environment.isAllowed() else {
            links.removeValue(forKey: request.link)?.close()
            return .failure(request, String(localized: "Mac 未开启「允许打开本机终端」。在 Mac 的「设置 › 远程控制 › 高级」中开启。"), isUnavailable: true)
        }
        guard let action = request.knownAction else {
            return .failure(request, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        if action == .open { return await open(request) }
        guard let link = links[request.link] else { return .closed(request) }
        link.touch()
        switch action {
        case .open: break
        case .send:
            guard let lines = request.lines, lines.reduce(0, { $0 + $1.count }) <= RemoteAgentLimits.requestBytes else {
                return .failure(request, String(localized: "内容太长，在 Mac 上发", comment: "手机上给 Code 会话发的一句话太长"))
            }
            for line in lines { await forward(line, over: link) }
        case .poll:
            let stream = await link.next(within: environment.pollWait)
            if stream == nil, link.isClosed {
                links[request.link] = nil
                return .closed(request)
            }
            return RemoteAgentReply(requestID: request.requestID, stream: stream)
        case .close:
            links.removeValue(forKey: request.link)?.close()
        }
        return RemoteAgentReply(requestID: request.requestID)
    }

    private func open(_ request: RemoteAgentRequest) async -> RemoteAgentReply {
        guard environment.isAvailable() else {
            return .failure(request, String(localized: "这台 Mac 上的 uTerm 没有带上执行程序，会话在终端里继续",
                                            comment: "手机上：Mac 的构建里没有放进 agentd"), isUnavailable: true)
        }
        guard links.count < Self.maxLinks else { return .failure(request, String(localized: "连着的设备太多，稍后再试")) }
        // App 自己那份也连上：设备开的会话由它记账、占住。
        await environment.host.start()
        do {
            let socket = try await environment.connect()
            links.updateValue(Link(socket: socket, idleLimit: environment.idleLimit), forKey: request.link)?.close()
        } catch {
            return .failure(request, AgentSessionText.message(for: error))
        }
        let link = request.link
        links[link]?.onIdle = { [weak self] in self?.links.removeValue(forKey: link)?.close() }
        return RemoteAgentReply(requestID: request.requestID, listedSessions: environment.listedSessions())
    }

    // MARK: 设备的请求

    private func forward(_ line: Data, over link: Link) async {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? String else { return }
        let method = object["method"] as? String ?? ""
        guard let allowed = Self.methods[method] else {
            return link.reject(id, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        let params = (object["params"] as? [String: Any] ?? [:]).filter { allowed.contains($0.key) }
        if method != "session.get", let session = params["sessionId"] as? String,
           environment.host.sessions.contains(where: { $0.remoteID == session && $0.botID != nil }) {
            return link.reject(id, String(localized: "这是 bot 的会话，到 bot 的聊天里说", comment: "手机上：普通会话的入口不能操作 bot 的会话"))
        }
        guard let request = try? AgentdWire.request(id: id, method: method, params: params) else { return }
        guard method == "session.resume" else { return link.send(request) }
        guard let tool = (params["provider"] as? String).flatMap(AgentHistoryTool.init(rawValue:)),
              let native = params["nativeSessionId"] as? String else { return link.reject(id, AgentSessionText.failed) }
        let key = AgentSessionWriters.Key(tool: tool, sessionID: native.lowercased())
        let writers = environment.host.writers, holder = UUID()
        // 先占住再查，同在 Mac 上续接（`CodeTabModel.continueRecord`）。
        guard writers.claim(key, for: holder) else { return link.reject(id, AgentSessionText.busyElsewhere) }
        var isBusy = writers.isTerminalWriting(key)
        if !isBusy { isBusy = await environment.isOpenElsewhere(tool, native) }
        guard !isBusy else {
            writers.release(chat: holder)
            return link.reject(id, AgentSessionText.busyInTerminal)
        }
        // 开成了就由 App 自己那份接着占。
        link.onReply(to: id) { [weak host = environment.host] session in
            writers.release(chat: holder)
            if let session, let mine = host?.sessions.first(where: { $0.remoteID == session }) { _ = writers.claim(key, for: mine.id) }
        }
        link.send(request)
    }

    // MARK: 一条线

    /// 解好的一条消息，从读的那边交过来就不再动。
    private nonisolated struct Message: @unchecked Sendable {
        let object: [String: Any]

        init?(_ line: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            self.object = object
        }
    }

    private final class Link {
        private let socket: AgentdSocket
        private var outbox = AgentdRelayOutbox()
        private var reader: Task<Void, Never>?
        private var waiter: CheckedContinuation<Void, Never>?
        private var replies: [String: (String?) -> Void] = [:]
        private var idle: Task<Void, Never>?
        private var lastBatch: ContinuousClock.Instant?
        private let idleLimit: Duration
        private(set) var isClosed = false
        var onIdle: () -> Void = {}

        init(socket: AgentdSocket, idleLimit: Duration) {
            self.socket = socket
            self.idleLimit = idleLimit
            // 解析在主线程外；处理完一条再读下一条。
            reader = Task.detached { [socket, weak self] in
                var splitter = AgentdLineSplitter()
                read: while let chunk = await socket.read() {
                    guard let lines = try? splitter.append(chunk) else { break }
                    for line in lines {
                        guard let message = Message(line), let self else { break read }
                        await self.receive(message.object)
                    }
                }
                await self?.close()
            }
            touch()
        }

        func touch() {
            idle?.cancel()
            idle = Task { [weak self, idleLimit] in
                guard (try? await Task.sleep(for: idleLimit)) != nil else { return }
                self?.onIdle()
            }
        }

        func send(_ line: Data) { socket.send(line) }

        func reject(_ id: String, _ message: String) {
            push(["protocolVersion": AgentdWire.protocolVersion, "type": "error", "requestId": id, "data": ["code": "refused", "message": message]])
        }

        func onReply(to id: String, _ action: @escaping (String?) -> Void) { replies[id] = action }

        /// bot 的会话设备上另有一处看（`RemoteConsoles.swift`），这里不给。
        private var bots: Set<String> = []

        private func isBot(_ state: [String: Any]) -> Bool {
            guard AgentdBotSession.botID(ofTag: state["tag"] as? String) != nil, let id = state["sessionId"] as? String else { return false }
            bots.insert(id)
            return true
        }

        private func receive(_ message: [String: Any]) {
            var message = message
            let data = message["data"] as? [String: Any] ?? [:]
            if message["type"] as? String == "session.added", isBot(data) { return }
            if let sessions = data["sessions"] as? [[String: Any]] {
                message["data"] = data.merging(["sessions": sessions.filter { !isBot($0) }]) { $1 }
            }
            if message["requestId"] == nil, let session = message["sessionId"] as? String, bots.contains(session) { return }
            if let id = message["requestId"] as? String, let reply = replies.removeValue(forKey: id) {
                reply(message["type"] as? String == "response" ? message["sessionId"] as? String : nil)
            }
            push(message)
        }

        private func push(_ message: [String: Any]) {
            outbox.push(message)
            wake()
        }

        private func wake() {
            waiter?.resume()
            waiter = nil
        }

        /// 下一段。只有输出在变时攒一会儿再给；到点还没有为 nil。
        func next(within limit: Duration) async -> Data? {
            wake() // 上一个还挂着的（设备重发了）：让它先回去。
            let clock = ContinuousClock(), deadline = clock.now + limit
            let ready = lastBatch.map { $0 + RemoteAgentLimits.updateInterval } ?? clock.now
            while !isClosed, !outbox.isUrgent, outbox.isEmpty || clock.now < ready, clock.now < deadline {
                let until = outbox.isEmpty ? deadline : min(ready, deadline)
                await wait(until: until)
            }
            lastBatch = clock.now
            return outbox.take().flatMap { try? ($0 as NSData).compressed(using: .zlib) as Data }
        }

        private func wait(until deadline: ContinuousClock.Instant) async {
            let timer = Task { [weak self] in
                guard (try? await Task.sleep(until: deadline)) != nil else { return }
                self?.wake()
            }
            defer { timer.cancel() }
            await withCheckedContinuation { continuation in
                wake()
                waiter = continuation
            }
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            idle?.cancel()
            socket.close()
            for reply in replies.values { reply(nil) }
            replies = [:]
            wake()
        }
    }
}

extension RemoteAgentActor {
    /// App 里接上 `agentd`。
    @MainActor
    static func live(settings: RemoteControlSettings, codeTabs: @escaping @MainActor () -> [RemoteCodeTabInfo]) -> RemoteAgentActor {
        let chat = CodeTabChatHost.live
        let relay = AgentdRelay(environment: .init(
            isAllowed: { [weak settings] in settings?.isLocalShellEnabled ?? false },
            isAvailable: chat.isAvailable, host: chat.host,
            connect: { AgentdSocket(try await LocalShellService.shared.client.openAgentd()) },
            isOpenElsewhere: { tool, sessionID in
                if BotStore.shared.profiles.contains(where: { $0.sessionID?.lowercased() == sessionID.lowercased() }) { return true }
                // Code 里跑着的终端：新开的 Codex 会话在进程参数里认不出来。
                let runs = codeTabs().flatMap(\.runs)
                if runs.contains(where: { $0.endedAt == nil && $0.sessionID?.lowercased() == sessionID.lowercased() }) { return true }
                return await BotRuntime.Environment.live.isOpenElsewhere(tool, sessionID)
            },
            listedSessions: { chat.defaults.stringArray(forKey: DefaultsKey.codeChatSessions) ?? [] }))
        return RemoteAgentActor { await relay.perform($0) }
    }
}
