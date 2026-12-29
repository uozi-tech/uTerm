import Foundation
import SwiftData

/// Mac 这头：替远控设备接上 `agentd`，一台设备一条线、一个连接（101 / 102 号消息，`RemoteAgentLink.swift`）。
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
        var use: @MainActor (AgentSessionUse.Target) async -> AgentSessionUse
        var listedSessions: @MainActor () -> [String]
        /// 设备指明了一台 SSH 主机时：换成那台主机上的；没有这台主机为 nil。
        var server: @MainActor (UUID) -> Server? = { _ in nil }
        var pollWait: Duration = RemoteAgentLimits.pollWait
        var idleLimit: Duration = RemoteAgentLimits.idleLimit
    }

    /// Mac 上的一台 SSH 主机，给设备用。
    struct Server {
        /// 连上它、看能不能用；不能用时返回给人看的原因。不在这里问要不要安装：用户在手机边上。
        var prepare: @MainActor (_ user: AnyObject) async -> String?
        var release: @MainActor (_ user: AnyObject) -> Void
        var host: AgentdHost
        var connect: AgentdHost.Connect
        var use: @MainActor (AgentSessionUse.Target) async -> AgentSessionUse
        /// 读它的文件、跑命令。
        var files: @MainActor () async throws -> any SFTPProviding
    }

    /// 每个请求能带的参数。
    private static let methods: [String: Set<String>] = [
        "session.list": [], "session.get": ["sessionId"], "session.close": ["sessionId"],
        "session.new": ["provider", "directory", "model", "approvalMode", "dispatch"],
        "session.resume": ["provider", "directory", "model", "approvalMode", "dispatch", "nativeSessionId", "followSettings", AgentSessionUse.ignoresSuspicion],
        "models.list": ["provider"], "approval.defaults": ["provider", "directory"],
        "model.defaults": ["provider", "directory", "model", "reasoningEffort", "nativeSessionId", "approvalMode"],
        "turn.send": ["sessionId", "prompt", "model", "approvalMode", "reasoningEffort", "planMode", "queue", "attachments"], "turn.cancel": ["sessionId", "clearQueue"],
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
        if action == .file { return await file(request) }
        guard let link = links[request.link] else { return .closed(request) }
        link.touch()
        switch action {
        case .open, .file: break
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
        if let id = request.server { return await open(request, server: id) }
        guard environment.isAvailable() else {
            return .failure(request, String(localized: "这台 Mac 上的 uTerm 没有带上执行程序，不能在这里聊天",
                                            comment: "手机上：Mac 的构建里没有放进 agentd"), isUnavailable: true)
        }
        guard links.count < Self.maxLinks else { return .failure(request, String(localized: "连着的设备太多，稍后再试")) }
        // App 自己那份也连上：设备开的会话由它记账、占住。
        await environment.host.start()
        do {
            let socket = try await environment.connect()
            add(Link(socket: socket, idleLimit: environment.idleLimit, host: environment.host, use: environment.use),
                for: request.link)
        } catch {
            return .failure(request, AgentSessionText.message(for: error))
        }
        return RemoteAgentReply(requestID: request.requestID, listedSessions: environment.listedSessions())
    }

    private func add(_ link: Link, for id: UUID) {
        links.updateValue(link, forKey: id)?.close()
        link.onIdle = { [weak self] in self?.links.removeValue(forKey: id)?.close() }
    }

    // MARK: SSH 主机

    private func open(_ request: RemoteAgentRequest, server id: UUID) async -> RemoteAgentReply {
        guard let server = environment.server(id) else {
            return .failure(request, String(localized: "这台 Mac 上没有这台主机", comment: "手机经 Mac 用 SSH 主机上的 Code"), isUnavailable: true)
        }
        guard links.count < Self.maxLinks else { return .failure(request, String(localized: "连着的设备太多，稍后再试")) }
        let user = LinkUser()
        if let reason = await server.prepare(user) {
            server.release(user)
            return .failure(request, reason, isUnavailable: true)
        }
        do {
            let link = Link(socket: try await server.connect(), idleLimit: environment.idleLimit, host: server.host,
                            use: server.use)
            link.onClose = { server.release(user) }
            add(link, for: request.link)
        } catch {
            server.release(user)
            return .failure(request, AgentSessionText.message(for: error))
        }
        return RemoteAgentReply(requestID: request.requestID, listedSessions: environment.listedSessions())
    }

    /// 一条线占着那台主机的连接。
    private final class LinkUser {}

    /// 历史记录要读的：只看、跑命令，不改文件。
    private func file(_ request: RemoteAgentRequest) async -> RemoteAgentReply {
        guard let id = request.server, let server = environment.server(id) else {
            return .failure(request, String(localized: "这台 Mac 上没有这台主机", comment: "手机经 Mac 用 SSH 主机上的 Code"))
        }
        guard let data = request.file, let wanted = try? JSONDecoder().decode(RemoteFileRequest.self, from: data) else {
            return .failure(request, AgentSessionText.message(for: AgentdWire.Failure.malformed))
        }
        do {
            let (reply, body) = try await AgentdServerFiles.perform(wanted, with: try await server.files())
            return RemoteAgentReply(requestID: request.requestID, stream: body, file: try JSONEncoder().encode(reply))
        } catch {
            return .failure(request, FriendlyError.describe(error))
        }
    }

    // MARK: 设备的请求

    private func forward(_ line: Data, over link: Link) async {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? String else { return }
        let method = object["method"] as? String ?? ""
        guard let allowed = Self.methods[method] else {
            return link.reject(id, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        var params = (object["params"] as? [String: Any] ?? [:]).filter { allowed.contains($0.key) }
        if method != "session.get", let session = params["sessionId"] as? String,
           link.host.sessions.contains(where: { $0.remoteID == session && $0.botID != nil }) {
            return link.reject(id, String(localized: "这是 bot 的会话，到 bot 的聊天里说", comment: "手机上：普通会话的入口不能操作 bot 的会话"))
        }
        let ignoresSuspicion = params.removeValue(forKey: AgentSessionUse.ignoresSuspicion) as? Bool == true
        guard let request = try? AgentdWire.request(id: id, method: method, params: params) else { return }
        guard method == "session.resume" else { return link.send(request) }
        guard let tool = (params["provider"] as? String).flatMap(AgentHistoryTool.init(rawValue:)),
              let native = params["nativeSessionId"] as? String else { return link.reject(id, AgentSessionText.failed) }
        let key = AgentSessionWriters.Key(tool: tool, sessionID: native.lowercased())
        let writers = link.host.writers, holder = UUID()
        // 先占住再查，同在 Mac 上续接（`CodeTabModel.continueRecord`）。
        guard writers.claim(key, for: holder) else { return link.reject(id, AgentSessionText.busyElsewhere) }
        func refuse(_ message: String, code: String = Link.refused) {
            writers.release(chat: holder)
            link.reject(id, message, code: code)
        }
        if writers.isTerminalWriting(key) { return refuse(AgentSessionText.busyInTerminal) }
        switch await link.use(.init(tool: tool, sessionID: native, directory: params["directory"] as? String)) {
        case .free: break
        case .open(let place): return refuse(AgentSessionText.open(at: place))
        case .suspected(let place):
            if !ignoresSuspicion { return refuse(AgentSessionText.mayBeOpen(tool, at: place), code: AgentSessionUse.suspectedCode) }
        }
        // 开成了就由 App 自己那份接着占。
        link.onReply(to: id) { [weak host = link.host] session in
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
        let host: AgentdHost
        let use: @MainActor (AgentSessionUse.Target) async -> AgentSessionUse
        var onClose: () -> Void = {}
        var onIdle: () -> Void = {}

        init(socket: AgentdSocket, idleLimit: Duration, host: AgentdHost,
             use: @escaping @MainActor (AgentSessionUse.Target) async -> AgentSessionUse) {
            self.host = host
            self.use = use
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

        static let refused = "refused"
        func reject(_ id: String, _ message: String, code: String = refused) {
            push(["protocolVersion": AgentdWire.protocolVersion, "type": "error", "requestId": id, "data": ["code": code, "message": message]])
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
            onClose()
        }
    }
}

extension RemoteAgentActor {
    /// App 里接上 `agentd`。
    @MainActor
    static func live(settings: RemoteControlSettings, container: ModelContainer) -> RemoteAgentActor {
        let chat = CodeTabChatHost.live
        let relay = AgentdRelay(environment: .init(
            isAllowed: { [weak settings] in settings?.isLocalShellEnabled ?? false },
            isAvailable: chat.isAvailable, host: chat.host,
            connect: { AgentdSocket(try await LocalShellService.shared.client.openAgentd()) },
            use: { target in
                // bot 的会话不给设备续接。
                if BotStore.shared.profiles.contains(where: { $0.sessionID?.lowercased() == target.sessionID.lowercased() }) { return .open(.init(app: "bot")) }
                return await BotRuntime.Environment.live.use(target)
            },
            listedSessions: { chat.defaults.stringArray(forKey: DefaultsKey.codeChatSessions) ?? [] },
            server: { AgentdRelay.Server.live($0, container: container) }))
        return RemoteAgentActor { await relay.perform($0) }
    }
}

extension AgentdRelay.Server {
    private static var files: [UUID: AgentdServerFiles] = [:]

    /// 已保存的主机。包里没带主机用的执行程序时没有。
    static func live(_ id: UUID, container: ModelContainer) -> AgentdRelay.Server? {
        guard let ssh = AgentdSSHHost.shared(serverID: id, container: container) else { return nil }
        let files = files[id] ?? AgentdServerFiles(connect: { try await AgentHistoryAccess.server(id: id, container: container) { _ in }(ClaudeHistoryHostKeyGate()) })
        Self.files[id] = files
        return AgentdRelay.Server(prepare: { user in
            await ssh.start(for: user)
            if ssh.isAvailable { return nil }
            guard ssh.needsInstall else { return ssh.note ?? String(localized: "Mac 连不上这台主机", comment: "手机经 Mac 用 SSH 主机上的 Code") }
            ssh.offerInstallInBackground()
            return String(localized: "这台主机还没有安装执行程序。Mac 上已弹出询问，同意并装好之后再试一次。", comment: "手机经 Mac 用 SSH 主机上的 Code")
        }, release: { ssh.stop(for: $0) }, host: ssh.host, connect: { try await ssh.open() },
           use: { await ssh.use(of: $0) }, files: { try await files.provider() })
    }
}

/// 设备经这台 Mac 读一台 SSH 主机的记录：文件通道用过之后留一会儿，不用每次重开。
@MainActor
final class AgentdServerFiles {
    private let connect: @MainActor () async throws -> any SFTPProviding
    private let idleLimit: Duration
    private var opening: Task<any SFTPProviding, any Error>?
    private var idle: Task<Void, Never>?

    init(idleLimit: Duration = .seconds(60), connect: @escaping @MainActor () async throws -> any SFTPProviding) {
        self.connect = connect
        self.idleLimit = idleLimit
    }

    func provider() async throws -> any SFTPProviding {
        idle?.cancel()
        idle = Task { [weak self, idleLimit] in
            guard (try? await Task.sleep(for: idleLimit)) != nil, let self else { return }
            let opened = self.opening
            self.opening = nil
            await (try? opened?.value)?.close()
        }
        if let opening, let provider = try? await opening.value, await provider.verifyConnectionAlive() { return provider }
        let task = Task { try await connect() }
        opening = task
        return try await task.value
    }

    /// 一条请求在 SSH 主机上怎么做。只认读记录用得到的几样。
    nonisolated static func perform(_ request: RemoteFileRequest, with provider: any SFTPProviding) async throws -> (RemoteFileReply, Data) {
        var reply = RemoteFileReply(id: request.id)
        let path = request.path ?? "."
        switch request.op {
        case .realpath:
            reply.path = try await provider.realPath(path == "~" ? "." : path)
        case .stat:
            let stat = try await provider.stat(path)
            reply.entry = RemoteFileEntry(name: (path as NSString).lastPathComponent, path: path,
                                          isDirectory: (stat.permissions ?? 0) & 0o170000 == 0o040000, size: stat.size,
                                          mtime: stat.mtime.timeIntervalSince1970, mode: stat.permissions ?? 0, uid: 0, gid: 0)
        case .list:
            reply.entries = try await provider.list(path: path).map {
                RemoteFileEntry(name: $0.name, isDirectory: $0.isDirectory, size: Int64($0.size ?? 0),
                                mtime: $0.modifiedAt?.timeIntervalSince1970 ?? 0, mode: $0.permissions ?? 0, uid: $0.uid ?? 0, gid: $0.gid ?? 0)
            }
        case .read:
            let length = min(max(request.length ?? 0, 0), RemoteFileLimits.maxChunkBytes)
            let data = try await provider.readRange(path, offset: request.offset ?? 0, length: length)
            reply.eof = data.count < length
            return (reply, data)
        case .exec:
            return (reply, Data(try await provider.exec(request.command ?? "").utf8))
        default:
            throw RemoteFileError(.failed, String(localized: "Mac 上的 uTerm 不认识这个操作。把 Mac 上的 uTerm 更新到最新版后再试"))
        }
        return (reply, Data())
    }
}
