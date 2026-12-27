import Foundation
import Observation

/// 设备上看一台配对过的 Mac 上的一个控制台（两端共用：iOS 的 Code 标签页、Mac 控制 Mac 的窗口都只画）。
///
/// 聊天按版本号增量同步（`RemoteConsoles.swift`）：先取最近一页，之后列表里这个控制台的版本号一变就取「这之后变了的」，
/// 按 id 换掉或接上。发消息、按卡片、答权限、起停都转给 Mac，做完 Mac 推来的列表版本号会变，聊天跟着更新。
@MainActor
@Observable
final class ConsoleRemoteChat {
    let consoleID: UUID
    /// 对面是谁（Mac 报的，`RemoteConsoleInfo.agent`）。
    var agentName = ConsoleCopy.defaultAgent
    /// 聊天记录，按时间先后。
    private(set) var items: [ConsoleChatItem] = []
    /// 更早的记录这次没取（Mac 只给最近一页）。
    private(set) var hasEarlier = false
    /// 第一次取到之前为 true。
    private(set) var isLoading = true
    /// 取到过至少一次。没取到过又不在取，就是没读出来（`error` 说原因），界面给「重试」。
    private(set) var hasLoaded = false
    /// 最近一次没做成的原因（给人看的）。
    var error: String?
    /// 正在发的请求个数（按钮转圈）。
    private(set) var pending = 0

    @ObservationIgnored private let perform: (RemoteConsoleRequest) async throws -> RemoteConsoleReply
    @ObservationIgnored private var revision: Int64?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var resyncNeeded = false
    /// 取过的附件。有上限（一张最多 3 MB、聊天对象跟着标签页一直在）：满了系统按需丢掉旧的，再看时重取。
    @ObservationIgnored private let attachmentCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = ConsoleRemoteChat.attachmentCacheBytes
        return cache
    }()
    nonisolated static let attachmentCacheBytes = 24_000_000

    /// `perform` 把请求交给 Mac（`RemoteMacClient.performConsoleRequest`，测试换成假的）。
    init(consoleID: UUID, perform: @escaping (RemoteConsoleRequest) async throws -> RemoteConsoleReply) {
        self.consoleID = consoleID
        self.perform = perform
    }

    convenience init(consoleID: UUID, client: RemoteMacClient) {
        self.init(consoleID: consoleID) { [weak client] request in
            guard let client else { throw RemoteProtocolError.closed }
            return try await client.performConsoleRequest(request)
        }
    }

    // MARK: - 同步

    /// 列表里这个控制台的版本号（`RemoteConsoleInfo.revision`）：比手上的新就去取。连上 / 重连之后也调一次（`nil` = 不知道，取一次）。
    func listed(revision listed: Int64?) {
        if let listed, let revision, listed <= revision, !isLoading { return }
        Task { await sync() }
    }

    /// 没读出来时点「重试」。
    func reload() async {
        isLoading = true
        await sync()
    }

    /// 取变了的记录。同时只跑一次：跑着时又要取，跑完再取一次。
    func sync() async { await sync(waitsForQuiet: true) }

    /// `waitsForQuiet: false`：只陪调用方取一轮，之后还要取（Mac 那边一直在变）就挪到后台接着取、先返回。
    /// 发消息、按卡片走这条：Claude 一直在出字（`/compact` 这种）时 Mac 每次变都推新版本号，陪到底就要等它停下来，
    /// 输入框一直清不掉、发送键一直灰着（2026-11-29 用户截图）。
    private func sync(waitsForQuiet: Bool) async {
        guard !syncing else { resyncNeeded = true; return }
        syncing = true
        repeat {
            resyncNeeded = false
            do {
                let reply = try await perform(RemoteConsoleRequest(action: .history, console: consoleID, since: revision))
                apply(reply)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            isLoading = false
        } while resyncNeeded && waitsForQuiet
        syncing = false
        if resyncNeeded { Task { await sync() } }
    }

    /// 合进一次 `history` 回复（测试直接调）。
    func apply(_ reply: RemoteConsoleReply) {
        hasLoaded = true
        let incoming = reply.items ?? []
        if reply.reset == true {
            items = incoming
            hasEarlier = reply.hasEarlier ?? false
        } else {
            var index = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            for item in incoming {
                if let at = index[item.id] {
                    items[at] = item
                } else {
                    index[item.id] = items.count
                    items.append(item)
                }
            }
            if items.count > ConsoleChatArchive.capacity { items.removeFirst(items.count - ConsoleChatArchive.capacity) }
        }
        if let next = reply.revision { revision = max(revision ?? next, next) }
    }

    // MARK: - 操作

    @discardableResult
    func send(text: String, files: [RemoteConsoleRequest.File] = []) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !files.isEmpty else { return false }
        return await run(RemoteConsoleRequest(action: .send, console: consoleID, text: trimmed,
                                              files: files.isEmpty ? nil : files))
    }

    func planAction(item: ConsoleChatItem, key: String, action: ConsoleWire.PlanAction, option: String? = nil,
                    draft: String? = nil) async {
        await run(RemoteConsoleRequest(action: .planAction, console: consoleID, item: item.id, key: key,
                                       planAction: action.rawValue, draft: draft, option: option))
    }

    /// 要选的项不按选项、自己写怎么处理（卡片上的「其他」）。旧版 Mac 不认这个操作时 `error` 说原因。
    @discardableResult
    func planAnswer(item: ConsoleChatItem, key: String, text: String) async -> Bool {
        await run(RemoteConsoleRequest(action: .answer, console: consoleID, text: text, item: item.id, key: key))
    }

    func answerPermission(item: ConsoleChatItem, _ answer: AgentdApproval.Answer) async {
        var request = RemoteConsoleRequest(action: .permission, console: consoleID, item: item.id, allow: true)
        switch answer {
        case .allow: break
        case .allowForSession: request.option = RemoteConsoleRequest.forSession
        case .deny(let feedback): (request.allow, request.text) = (false, feedback)
        }
        await run(request)
    }

    /// 改自己发过的一条消息。Mac 那边做不成（旧版桥接、旧版 Mac）时 `error` 说原因。
    @discardableResult
    func edit(item: ConsoleChatItem, text: String) async -> Bool {
        await run(RemoteConsoleRequest(action: .edit, console: consoleID, text: text, item: item.id))
    }

    @discardableResult
    func recall(item: ConsoleChatItem) async -> Bool {
        await run(RemoteConsoleRequest(action: .recall, console: consoleID, item: item.id))
    }

    /// 把排着的一条插进 Claude 正在做的这一轮。做不成（旧版桥接、旧版 Mac、带附件）时 `error` 说原因。
    @discardableResult
    func steer(item: ConsoleChatItem) async -> Bool {
        await run(RemoteConsoleRequest(action: .steer, console: consoleID, item: item.id))
    }

    /// 停下 Claude 正在做的这一轮，排着的这一条马上交给它。
    @discardableResult
    func interrupt(item: ConsoleChatItem) async -> Bool {
        await run(RemoteConsoleRequest(action: .interrupt, console: consoleID, item: item.id))
    }

    /// 菜单里出不出「编辑」「撤回」：自己发的、没撤回过的消息。Mac 那边还要看桥接，做不成时报原因。
    static func isRevisable(_ item: ConsoleChatItem) -> Bool {
        item.role == .user && item.kind == .message && item.recalled != true
    }

    func configure(_ options: RemoteConsoleInfo.Options) async -> Bool {
        await run(RemoteConsoleRequest(action: .configure, console: consoleID, options: options))
    }

    func start() async { await run(RemoteConsoleRequest(action: .start, console: consoleID)) }
    func stop() async { await run(RemoteConsoleRequest(action: .stop, console: consoleID)) }
    func restart() async { await run(RemoteConsoleRequest(action: .restart, console: consoleID)) }

    /// 附件内容（图片缩略图、打开文件）。取过的留着。
    func attachment(_ info: ConsoleAttachmentInfo) async -> Data? {
        if let cached = attachmentCache.object(forKey: info.id as NSString) { return cached as Data }
        guard info.size <= RemoteConsoleLimits.attachmentBytes else { return nil }
        guard let reply = try? await perform(RemoteConsoleRequest(action: .attachment, console: consoleID,
                                                                  attachment: info.id)),
              let data = reply.data else { return nil }
        attachmentCache.setObject(data as NSData, forKey: info.id as NSString, cost: data.count)
        return data
    }

    @discardableResult
    private func run(_ request: RemoteConsoleRequest) async -> Bool {
        pending += 1
        defer { pending -= 1 }
        do {
            _ = try await perform(request)
            error = nil
            await sync(waitsForQuiet: false)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
