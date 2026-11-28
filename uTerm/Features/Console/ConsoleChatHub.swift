import Darwin
import Foundation
import Observation

/// 一个控制台的聊天：聊天窗口（用户）和桥接（Claude）在这里碰头。
///
/// - 用户发消息、点计划卡片的按钮、答权限确认 → 记进聊天记录，同时排进 `inbox`，等桥接来 poll。
/// - 桥接 `console-post` → 变成聊天记录里的一条（回复、提醒、计划卡片……）。
/// - 桥接多久没来 poll 就算断开（Claude Code 退出、桥接崩了），聊天窗口据此提示。
///
/// 记录与排队的事件存在容器里（`ConsoleChatStorage`），App 重启接着用。
@MainActor
@Observable
final class ConsoleChatHub {
    let consoleID: UUID
    private(set) var items: [ConsoleChatItem]
    /// 桥接上一次 hello 报的信息。
    private(set) var bridge: ConsoleBridgeHello?
    /// 桥接最近一次来 poll / post 的时刻。
    private(set) var lastBridgeContact: Date?
    /// 正挂着等事件的 poll 个数。挂着就是连着。
    private(set) var waitingPolls = 0
    /// Claude 自报的状态（`status` 投递），只显示用。
    private(set) var claudeStatus: String?

    @ObservationIgnored private var inbox: ConsoleInbox
    /// 这个控制台用过的 Claude Code 会话 ID（见 `ConsoleBridgeHello.session`）。Code 标签页的历史列表藏掉这些。
    private(set) var sessionIDs: [String] = []
    @ObservationIgnored private let storage: ConsoleChatStorage
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private let now: () -> Date

    /// 多久没有 poll 算断开。比 `ConsoleWire.maxPollSeconds` 长一截：桥接回完一次马上再问，中间只隔几毫秒。
    nonisolated static let bridgeTimeout: TimeInterval = 75

    init(consoleID: UUID, storage: ConsoleChatStorage? = nil, now: @escaping () -> Date = Date.init) {
        self.consoleID = consoleID
        self.storage = storage ?? ConsoleChatStorage(consoleID: consoleID)
        self.now = now
        let archive = self.storage.load()
        items = archive.items
        inbox = archive.inbox
        sessionIDs = archive.sessionIDs ?? []
    }

    // MARK: - 状态

    var isBridgeConnected: Bool {
        if waitingPolls > 0 { return true }
        guard let lastBridgeContact else { return false }
        return now().timeIntervalSince(lastBridgeContact) < Self.bridgeTimeout
    }

    /// 还没被 Claude 取走的消息数（桥接不在时排着的）。
    var undeliveredCount: Int { inbox.pending.count }

    func url(for attachment: ConsoleStoredAttachment) -> URL { storage.url(for: attachment) }

    // MARK: - 用户这一侧

    /// 发一条消息，带若干附件（已经读进来的数据）。
    func send(text: String, files: [(name: String, data: Data)]) throws {
        let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ConsoleWire.maxTextLength))
        guard !trimmed.isEmpty || !files.isEmpty else { return }
        let stored = try files.prefix(ConsoleWire.maxFilesPerPost).map { try storage.store($0.data, name: $0.name, mime: nil) }
        let item = ConsoleChatItem(role: .user, kind: .message, text: trimmed, attachments: stored, delivered: false)
        items.append(item)
        let sentAt = ControlProtocol.iso8601(item.date)
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.message, messageID: item.id, text: trimmed,
                         attachments: stored.map(\.info), sentAt: sentAt)
        }
        changed()
    }

    /// 点了计划卡片上的按钮。`edit` 带新措辞。卡片已经过期、这一项已经处理过的不再发。
    func planAction(itemID: String, key: String, action: ConsoleWire.PlanAction, editedDraft: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == itemID }), let plan = items[index].plan,
              plan.items.contains(where: { $0.key == key }), ConsoleWire.isPlanItemKey(key) else { return }
        let current = items[index].itemStates?[key]?.status ?? ConsoleWire.ItemStatus.pending
        guard current == ConsoleWire.ItemStatus.pending else { return }
        if action == .approve, plan.items.first(where: { $0.key == key })?.contested == true { return }
        var draft: String?
        if action == .edit {
            draft = editedDraft?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let draft, !draft.isEmpty else { return }
        }
        var states = items[index].itemStates ?? [:]
        switch action {
        case .approve: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.approved)
        case .skip: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.skipped)
        // 改措辞不等于批准：这一项照样待批，只是草稿换了。
        case .edit: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.pending, draft: draft)
        }
        items[index].itemStates = states
        let actionID = String(UUID().uuidString.lowercased().prefix(16))
        let sentAt = ControlProtocol.iso8601(now())
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.planAction, messageID: itemID, text: draft,
                         planID: plan.planID, itemKey: key, action: action.rawValue, actionID: actionID, sentAt: sentAt)
        }
        changed()
    }

    /// 权限确认的回答。已经答过或作废的不再发。
    func answerPermission(itemID: String, allow: Bool) {
        guard let index = items.firstIndex(where: { $0.id == itemID }), items[index].verdict == nil,
              let request = items[index].permission else { return }
        let behavior = allow ? "allow" : "deny"
        items[index].verdict = behavior
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.permissionVerdict, requestID: request.requestID,
                         behavior: behavior)
        }
        changed()
    }

    /// 系统提示（控制台启动、退出）。不发给 Claude。
    func note(_ text: String) {
        items.append(ConsoleChatItem(role: .system, kind: .status, text: text))
        changed()
    }

    func clearHistory() {
        for attachment in items.flatMap(\.attachments) { try? FileManager.default.removeItem(at: storage.url(for: attachment)) }
        items.removeAll()
        changed()
    }

    // MARK: - 桥接这一侧

    func hello(_ hello: ConsoleBridgeHello) {
        let wasConnected = isBridgeConnected
        bridge = hello
        lastBridgeContact = now()
        if let session = hello.session?.trimmingCharacters(in: .whitespaces), !session.isEmpty,
           !sessionIDs.contains(session) {
            sessionIDs.append(session)
            if sessionIDs.count > ConsoleChatArchive.sessionCapacity {
                sessionIDs.removeFirst(sessionIDs.count - ConsoleChatArchive.sessionCapacity)
            }
            scheduleSave()
        }
        if !wasConnected {
            note(String(localized: "Claude 已连上聊天", comment: "控制台聊天：桥接进程连上了"))
        }
    }

    /// 长轮询。先确认 `cursor` 及之前的已送达，有新事件马上回，没有就等到有或者到时限。
    func poll(cursor: Int64, waitSeconds: Double) async -> (events: [ConsoleEvent], cursor: Int64) {
        lastBridgeContact = now()
        let cursor = inbox.normalizedCursor(cursor)
        acknowledge(through: cursor)
        var events = inbox.events(after: cursor)
        if events.isEmpty, waitSeconds > 0 {
            waitingPolls += 1
            await waitForEvent(seconds: min(waitSeconds, ConsoleWire.maxPollSeconds))
            waitingPolls -= 1
            lastBridgeContact = now()
            events = inbox.events(after: cursor)
        }
        return (events, events.last?.seq ?? cursor)
    }

    /// 桥接投来的一条。`files` 是随请求交来的内容（已经从 fd 读出来）。
    @discardableResult
    func post(_ post: ConsolePost, files: [(name: String, mime: String?, data: Data)]) throws -> ConsoleChatItem? {
        lastBridgeContact = now()
        switch post.kind {
        case ConsoleWire.PostKind.reply, ConsoleWire.PostKind.notify:
            let stored = try files.prefix(ConsoleWire.maxFilesPerPost).map {
                try storage.store($0.data, name: $0.name, mime: $0.mime)
            }
            let text = String((post.text ?? "").prefix(ConsoleWire.maxTextLength))
            guard !text.isEmpty || !stored.isEmpty else { return nil }
            let item = ConsoleChatItem(role: .claude, kind: post.kind == ConsoleWire.PostKind.notify ? .notify : .message,
                                       text: text, attachments: stored, replyTo: post.replyTo)
            items.append(item)
            changed()
            return item
        case ConsoleWire.PostKind.planCard:
            guard var plan = post.plan, !plan.items.isEmpty else { return nil }
            plan.items = plan.items.filter { ConsoleWire.isPlanItemKey($0.key) }
            // 同一份计划再发一次（Claude 改了内容）：老卡片作废，新卡片接着。
            for index in items.indices where items[index].plan?.planID == plan.planID {
                var states = items[index].itemStates ?? [:]
                for planItem in items[index].plan?.items ?? [] where states[planItem.key] == nil {
                    states[planItem.key] = ConsoleItemState(status: ConsoleWire.ItemStatus.expired)
                }
                items[index].itemStates = states
            }
            let item = ConsoleChatItem(role: .claude, kind: .plan, text: post.text ?? plan.title, plan: plan, itemStates: [:])
            items.append(item)
            changed()
            return item
        case ConsoleWire.PostKind.cardUpdate:
            guard let update = post.update,
                  let index = items.lastIndex(where: { $0.plan?.planID == update.planID }) else { return nil }
            var states = items[index].itemStates ?? [:]
            let previous = states[update.itemKey]
            states[update.itemKey] = ConsoleItemState(status: update.status, note: update.note,
                                                      draft: update.draft ?? previous?.draft)
            items[index].itemStates = states
            changed()
            return items[index]
        case ConsoleWire.PostKind.permissionRequest:
            guard let request = post.permission, ConsoleWire.isPermissionRequestID(request.requestID) else { return nil }
            let item = ConsoleChatItem(role: .claude, kind: .permission, text: request.description, permission: request)
            items.append(item)
            changed()
            return item
        case ConsoleWire.PostKind.permissionResolved:
            guard let requestID = post.permission?.requestID ?? post.text,
                  let index = items.lastIndex(where: { $0.permission?.requestID == requestID }),
                  items[index].verdict == nil else { return nil }
            items[index].verdict = "resolved"
            changed()
            return items[index]
        case ConsoleWire.PostKind.status:
            claudeStatus = post.status
            return nil
        default:
            // 新版桥接的新种类：旧 App 不认，忽略，不报错（线格式只加不改）。
            return nil
        }
    }

    /// 取一个附件的内容（`console-fetch`）。
    func attachmentData(_ id: String) throws -> (info: ConsoleAttachmentInfo, url: URL) {
        guard let stored = items.lazy.flatMap(\.attachments).first(where: { $0.info.id == id }) else {
            throw ConsoleAttachmentError.notFound
        }
        return (stored.info, storage.url(for: stored))
    }

    // MARK: - 内部

    private func acknowledge(through cursor: Int64) {
        let delivered = inbox.acknowledge(through: cursor)
        guard !delivered.isEmpty else { return }
        let ids = Set(delivered.compactMap { $0.kind == ConsoleWire.EventKind.message ? $0.messageID : nil })
        for index in items.indices where ids.contains(items[index].id) { items[index].delivered = true }
        scheduleSave()
    }

    private func waitForEvent(seconds: Double) async {
        let id = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.wake(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake(id) }
        }
        timer.cancel()
    }

    private func wake(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }

    private func wakeAll() {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending.values { continuation.resume() }
    }

    private func changed() {
        if !inbox.isEmpty { wakeAll() }
        scheduleSave()
    }

    /// 合并同一拍里的多次改动，只写一次盘。
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            self.saveNow()
        }
    }

    func saveNow() {
        try? storage.save(ConsoleChatArchive(items: items, inbox: inbox, sessionIDs: sessionIDs))
    }
}
