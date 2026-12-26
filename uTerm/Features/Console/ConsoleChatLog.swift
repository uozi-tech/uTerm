import Foundation

/// 聊天窗口里的一条。用户发的、Claude 回的、计划卡片、权限确认、系统提示都是它，靠 `kind` 区分。
nonisolated struct ConsoleChatItem: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable {
        case user
        case claude
        case system
    }

    enum Kind: String, Codable, Sendable {
        /// 普通消息（两个方向）。
        case message
        /// Claude 主动推的提醒（「计划好了」）。
        case notify
        /// 计划卡片。
        case plan
        /// 工具权限确认。
        case permission
        /// 系统提示。
        case status
    }

    var id: String
    var date: Date
    var role: Role
    var kind: Kind
    var text: String
    var attachments: [ConsoleStoredAttachment]
    /// Claude 的回复对的是哪条消息。
    var replyTo: String?
    /// 用户的消息：已经交给会话、或者排在它后面。
    var delivered: Bool?
    /// 用户的消息：已读回执（`ConsoleWire.Receipt`；正忙排着 / 已经交出去）。
    var receipt: String?
    var plan: ConsolePlanCard?
    /// 计划卡片每一项的状态，按 `ConsolePlanItem.key`。
    var itemStates: [String: ConsoleItemState]?
    var permission: ConsolePermissionRequest?
    /// 权限确认的结果：`allow` / `deny` / `resolved`（别处答了或作废）。
    var verdict: String?
    /// 用户的消息：发出去以后改过（`text` 是改过的）。
    var edited: Bool?
    /// 用户的消息：撤回了。`text` 换成「撤回了一条消息」（给不认这个字段的旧版设备看），附件删掉。
    var recalled: Bool?
    /// 改 / 撤回的时候 Claude 已经看过原来的（另外告诉了它）。
    var revisedAfterRead: Bool?
    /// 用户的消息：排着的时候用户选了「插进这一轮」，加进了正在做的那一轮（`receipt` 同时记已读）。
    var steered: Bool?
    /// 这一条是谁说的（Claude / Codex……）：bot 换过工具时才记，没记的就是现在这个。
    var agent: String?
    /// 只有旧版控制台写：「插进这一轮」的文字粘贴进了终端的输入框、没有发出。留着给设备连旧版 Mac 时显示。
    var leftInTerminal: Bool?
    /// 用户的消息：排着的时候没了（控制台迁成 bot 时还没交出去的），要重新发送。
    var dropped: Bool?
    /// 排着的消息上「插进这一轮」「打断」此刻能不能按（Mac 的 `ConsoleChatHub` 算好写在记录上，两端界面照着置灰；
    /// 不排着时为 nil）。旧版 Mac 不写，设备上就照旧都能按，做不成时 Mac 回原因。
    var steerable: Bool?
    var interruptible: Bool?

    init(id: String = ConsoleChatItem.newID(), date: Date = Date(), role: Role, kind: Kind, text: String,
         attachments: [ConsoleStoredAttachment] = [], replyTo: String? = nil, delivered: Bool? = nil,
         plan: ConsolePlanCard? = nil, itemStates: [String: ConsoleItemState]? = nil,
         permission: ConsolePermissionRequest? = nil, verdict: String? = nil) {
        self.id = id
        self.date = date
        self.role = role
        self.kind = kind
        self.text = text
        self.attachments = attachments
        self.replyTo = replyTo
        self.delivered = delivered
        self.plan = plan
        self.itemStates = itemStates
        self.permission = permission
        self.verdict = verdict
    }

    static func newID() -> String { UUID().uuidString.lowercased() }

    /// 用户的消息排着（Claude 正忙，回执 `queued`）：这时可以「插进这一轮」或「打断」。
    var isQueued: Bool {
        role == .user && kind == .message && recalled != true && receipt == ConsoleWire.Receipt.queued
    }
}

nonisolated struct ConsoleItemState: Codable, Equatable, Sendable {
    /// `ConsoleWire.ItemStatus`。
    var status: String
    var note: String?
    /// 改过措辞后的草稿；nil 用卡片上原来的。
    var draft: String?
    /// 带选项的项选了哪个（`ConsolePlanOption.id`）。
    var option: String?
    /// 带选项的项没按选项、自己写的答复（卡片上的「其他」）。这之前的版本不认，只看得到「已选定，待执行」。
    var answer: String?

    init(status: String, note: String? = nil, draft: String? = nil, option: String? = nil, answer: String? = nil) {
        self.status = status
        self.note = note
        self.draft = draft
        self.option = option
        self.answer = answer
    }
}

/// 存在本机的附件：公开信息 + 在聊天目录里的文件名。
nonisolated struct ConsoleStoredAttachment: Codable, Equatable, Hashable, Sendable, Identifiable {
    var info: ConsoleAttachmentInfo
    /// `files/` 下的文件名（`<id>-<safeName>`）。
    var fileName: String

    var id: String { info.id }
}

/// 用户做了、还没交给会话的事件。序号递增；交出去一件拿掉一件，没在跑、正忙时一直排着。
nonisolated struct ConsoleInbox: Codable, Equatable, Sendable {
    private(set) var nextSeq: Int64 = 1
    private(set) var pending: [ConsoleEvent] = []
    /// 最多排多少。超了丢最早的：没人收的事件攒着没有意义，聊天记录里还有。
    static let capacity = 500

    var isEmpty: Bool { pending.isEmpty }

    @discardableResult
    mutating func enqueue(_ make: (Int64) -> ConsoleEvent) -> ConsoleEvent {
        let event = make(nextSeq)
        nextSeq += 1
        pending.append(event)
        if pending.count > Self.capacity { pending.removeFirst(pending.count - Self.capacity) }
        return event
    }

    mutating func remove(where isGone: (ConsoleEvent) -> Bool) { pending.removeAll(where: isGone) }

    /// 还排着的那条消息的序号。
    func seq(ofMessage id: String) -> Int64? {
        pending.first { $0.kind == ConsoleWire.EventKind.message && $0.messageID == id }?.seq
    }

    /// 改排着的那条消息：`text` 为 nil 是撤回（从队里拿掉）。
    mutating func revise(message id: String, text: String?) {
        guard let index = pending.firstIndex(where: { $0.kind == ConsoleWire.EventKind.message && $0.messageID == id })
        else { return }
        if let text {
            pending[index].text = text
        } else {
            pending.remove(at: index)
        }
    }
}

/// 一个 bot 的聊天记录在磁盘上的样子：`<容器>/Application Support/uTerm/Bots/<id>/chat.json` +
/// `files/` 下的附件。只存本机，不进 SwiftData / CloudKit。
nonisolated struct ConsoleChatArchive: Codable, Equatable, Sendable {
    var items: [ConsoleChatItem] = []
    var inbox = ConsoleInbox()
    /// 用过的会话 ID，新的在后面。可选：老的 chat.json 没有这个键。
    var sessionIDs: [String]?
    /// 已经放进聊天的内容的编号（`ConsoleChatHub.claim`）。
    var posted: [String]?

    /// 聊天记录只留最近这么多条（附件文件随条目一起删）。
    static let capacity = 1000
    /// 会话 ID 只记最近这么多个。
    static let sessionCapacity = 200
    static let postedCapacity = 1000
}

nonisolated struct ConsoleChatStorage: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// `base` 缺省是 `<Application Support>/uTerm/`（同 `ControlProtocol.applicationSupportDirectory`，那个类型不编进 iOS）。
    init(botID: UUID, base: URL = ConsoleChatStorage.defaultBase) {
        directory = base.appending(path: "Bots", directoryHint: .isDirectory)
            .appending(path: botID.uuidString.lowercased(), directoryHint: .isDirectory)
    }

    /// 旧版控制台放记录的地方：只在迁移时读（`BotMigration`）。
    static func legacyConsole(_ id: UUID, base: URL = ConsoleChatStorage.defaultBase) -> ConsoleChatStorage {
        ConsoleChatStorage(directory: base.appending(path: "Console", directoryHint: .isDirectory)
            .appending(path: id.uuidString.lowercased(), directoryHint: .isDirectory))
    }

    static var defaultBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "uTerm", directoryHint: .isDirectory).standardizedFileURL
    }

    var archiveURL: URL { directory.appending(path: "chat.json") }
    var filesDirectory: URL { directory.appending(path: "files", directoryHint: .isDirectory) }

    func load() -> ConsoleChatArchive { loadIfReadable() ?? ConsoleChatArchive() }

    /// 没有、读不懂为 nil。
    func loadIfReadable() -> ConsoleChatArchive? {
        (try? Data(contentsOf: archiveURL)).flatMap { try? Self.decoder.decode(ConsoleChatArchive.self, from: $0) }
    }

    /// 超出上限的旧条目连同附件删掉，然后原子地写一份。
    func save(_ archive: ConsoleChatArchive) throws {
        var archive = archive
        if archive.items.count > ConsoleChatArchive.capacity {
            let dropped = archive.items.prefix(archive.items.count - ConsoleChatArchive.capacity)
            for attachment in dropped.flatMap(\.attachments) { try? FileManager.default.removeItem(at: url(for: attachment)) }
            archive.items.removeFirst(dropped.count)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.encoder.encode(archive).write(to: archiveURL, options: .atomic)
    }

    func url(for attachment: ConsoleStoredAttachment) -> URL { filesDirectory.appending(path: attachment.fileName) }

    /// 存一个附件，返回它的记录。大小超过上限抛 `ConsoleAttachmentError.tooLarge`。
    func store(_ data: Data, name: String, mime: String?) throws -> ConsoleStoredAttachment {
        guard Int64(data.count) <= ConsoleWire.maxAttachmentBytes else { throw ConsoleAttachmentError.tooLarge }
        let safe = ConsoleWire.safeName(name)
        let type = mime.flatMap { $0.isEmpty ? nil : $0 } ?? ConsoleWire.mimeType(forName: safe)
        let id = String(UUID().uuidString.lowercased().prefix(12))
        let stored = ConsoleStoredAttachment(
            info: ConsoleAttachmentInfo(id: id, name: safe, mime: type, size: Int64(data.count),
                                        kind: ConsoleWire.attachmentKind(forMime: type)),
            fileName: "\(id)-\(safe)")
        try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        try data.write(to: url(for: stored), options: .atomic)
        return stored
    }

    /// 整个聊天记录（删 bot 时）。
    func removeAll() { try? FileManager.default.removeItem(at: directory) }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

nonisolated enum ConsoleAttachmentError: Error, Equatable {
    case tooLarge
    case notFound
    case unreadable
}
