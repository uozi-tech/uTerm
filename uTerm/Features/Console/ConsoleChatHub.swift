import Foundation
import Observation

/// 一个 bot 的聊天：聊天窗口（用户，含远控的设备）和跑着它的会话（`BotDriver`）在这里碰头。
///
/// - 用户发消息、点计划卡片的按钮、答权限确认 → 记进聊天记录，同时排进 `inbox`，由 `BotDriver` 一轮一轮交给会话。
/// - 会话说的话、调的工具 → `post`，变成聊天记录里的一条（回复、提醒、计划卡片……）。
///
/// 记录与排队的事件存在容器里（`ConsoleChatStorage`），App 重启接着用。类型名沿用「控制台」：设备上的线格式就叫这个
///（`RemoteConsoles.swift`）。
@MainActor
@Observable
final class ConsoleChatHub {
    let consoleID: UUID
    private(set) var items: [ConsoleChatItem] {
        didSet { trackChanges(from: oldValue) }
    }
    /// 聊天的版本号（远控设备据此只取变了的记录，`RemoteConsoleReply`）。从这次启动的毫秒时刻起算、每次改动 +1，
    /// App 重启后仍比之前的大；比 `baseRevision` 旧的请求整份重给。
    private(set) var revision: Int64
    @ObservationIgnored private let baseRevision: Int64
    /// 聊天被清空过的那一刻的版本号：比它旧的请求整份重给。
    @ObservationIgnored private var resetRevision: Int64
    /// 每条记录最后一次变化时的版本号、第一次出现时的版本号。启动时读进来的都算 `baseRevision`。
    @ObservationIgnored private var itemRevisions: [String: Int64] = [:]
    @ObservationIgnored private var itemCreated: [String: Int64] = [:]
    /// 会话接得上（`BotDriver` 连着 `agentd`）。
    var isConnected = false
    /// 正在做一轮。
    var isWorking = false
    /// 跑的是什么（Claude / Codex），界面上的称呼。
    var agentName = ConsoleCopy.defaultAgent

    /// 要滚到的那张卡片（在过程里点了「已批准：…」）；聊天滚过去就清掉。
    var revealedCard: String?

    @ObservationIgnored private var inbox: ConsoleInbox
    /// 这个 bot 用过的会话 ID。Code 标签页的历史列表藏掉这些。
    private(set) var sessionIDs: [String] = []
    @ObservationIgnored private let storage: ConsoleChatStorage
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private var isRemoved = false
    @ObservationIgnored private let now: () -> Date
    /// 已经放进聊天的（一段回复、一次工具调用……的编号）：断线重连、App 重启后同样的内容会再来一遍，不放两次。
    @ObservationIgnored private var posted: [String]
    /// 用户做了什么、有东西要交给会话。
    @ObservationIgnored var onEvents: (() -> Void)?
    /// 把排着的一条加进正在做的这一轮。收不下时抛原因。
    @ObservationIgnored var steerTurn: ((ConsoleEvent) async throws -> Void)?
    /// 停下正在做的这一轮。没有在做的时候 false。
    @ObservationIgnored var interruptTurn: (() -> Bool)?
    /// 正在交给会话的消息：这期间不能改、不能撤回。
    private(set) var inFlight: Set<String> = []

    init(consoleID: UUID, storage: ConsoleChatStorage? = nil, now: @escaping () -> Date = Date.init) {
        self.consoleID = consoleID
        self.storage = storage ?? ConsoleChatStorage(botID: consoleID)
        self.now = now
        let archive = self.storage.load()
        let start = Int64((now().timeIntervalSince1970 * 1000).rounded())
        baseRevision = start
        resetRevision = start
        revision = start
        items = archive.items
        inbox = archive.inbox
        sessionIDs = archive.sessionIDs ?? []
        posted = archive.posted ?? []
        refreshQueuedActions()
    }

    // MARK: - 版本号（远控设备的增量同步）

    private func trackChanges(from old: [ConsoleChatItem]) {
        let previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let next = revision + 1
        var changed = false
        for item in items where previous[item.id] != item {
            itemRevisions[item.id] = next
            if previous[item.id] == nil { itemCreated[item.id] = next }
            changed = true
        }
        if items.isEmpty, !old.isEmpty {
            resetRevision = next
            itemRevisions.removeAll()
            itemCreated.removeAll()
            changed = true
        }
        if changed { revision = next }
    }

    /// 给远控设备的聊天记录：`since` 之后变了的；`since` 为 nil、比这次启动或上次清空还旧时整份重给（`reset`），
    /// 一次最多 `RemoteConsoleLimits.historyPage` 条、JSON 不超过 `historyBytes`（多的从最早的丢，`hasEarlier`）。
    func remoteHistory(since: Int64?) -> (items: [ConsoleChatItem], revision: Int64, reset: Bool, hasEarlier: Bool) {
        let reset = since.map { $0 < max(baseRevision, resetRevision) } ?? true
        let candidates = reset ? items : items.filter { (itemRevisions[$0.id] ?? baseRevision) > since! }
        var page = Array(candidates.suffix(RemoteConsoleLimits.historyPage))
        var bytes = page.reduce(0) { $0 + ((try? JSONEncoder().encode($1).count) ?? 0) }
        while bytes > RemoteConsoleLimits.historyBytes, page.count > 1 {
            bytes -= (try? JSONEncoder().encode(page.removeFirst()).count) ?? 0
        }
        return (page, revision, reset, reset && page.count < candidates.count)
    }

    /// 等着用户的：没处理的计划项（老卡片作废了的不算）、没答的权限确认。
    var waitingCount: Int {
        items.reduce(0) { count, item in
            if item.kind == .permission, item.verdict == nil { return count + 1 }
            guard let plan = item.plan else { return count }
            return count + plan.items.filter { planItem in
                (item.itemStates?[planItem.key]?.status ?? ConsoleWire.ItemStatus.pending) == ConsoleWire.ItemStatus.pending
            }.count
        }
    }

    /// 最近一件要用户注意的事：Claude 的提醒、计划卡片、权限确认（远控设备据此发通知，Mac 也据此发系统通知）。
    var attention: RemoteConsoleInfo.Attention? {
        guard let item = items.last(where: { [.notify, .plan, .permission].contains($0.kind) && $0.role == .claude }) else {
            return nil
        }
        let text: String
        switch item.kind {
        case .plan: text = item.plan?.title ?? item.text
        case .permission:
            text = [item.permission?.toolName, item.permission?.description].compactMap { $0 }.joined(separator: " · ")
        default: text = item.text
        }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return RemoteConsoleInfo.Attention(seq: itemCreated[item.id] ?? baseRevision, kind: item.kind.rawValue,
                                           text: String(line.prefix(200)), item: item.id)
    }

    // MARK: - 状态

    /// 还没交给会话的（没在跑时排着的）。
    var undeliveredCount: Int { inbox.pending.count }

    func url(for attachment: ConsoleStoredAttachment) -> URL { storage.url(for: attachment) }

    // MARK: - 用户这一侧

    /// 发一条消息，带若干附件（已经读进来的数据）。有一个存不下（太大）就把已经存下的删掉，整条不发。
    func send(text: String, files: [(name: String, data: Data)]) throws {
        let trimmed = Self.trimmedMessage(text)
        guard !trimmed.isEmpty || !files.isEmpty else { return }
        var stored: [ConsoleStoredAttachment] = []
        do {
            for file in files.prefix(ConsoleWire.maxFilesPerPost) {
                stored.append(try storage.store(file.data, name: file.name, mime: nil))
            }
        } catch {
            ConsoleAttachmentImport.remove(stored, from: storage)
            throw error
        }
        appendUserMessage(trimmed, attachments: stored)
    }

    /// 发一条消息，附件是用户挑的文件（Mac 的聊天窗口）：先看大小、再读、再存，都在主线程外
    ///（`ConsoleAttachmentImport`）；有一个读不出或太大就把已经存下的删掉，整条不发。
    func send(text: String, fileURLs: [URL]) async throws {
        let trimmed = Self.trimmedMessage(text)
        guard !trimmed.isEmpty || !fileURLs.isEmpty else { return }
        let stored = try await ConsoleAttachmentImport.store(Array(fileURLs.prefix(ConsoleWire.maxFilesPerPost)),
                                                             in: storage)
        appendUserMessage(trimmed, attachments: stored)
    }

    private nonisolated static func trimmedMessage(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ConsoleWire.maxTextLength))
    }

    private func appendUserMessage(_ trimmed: String, attachments stored: [ConsoleStoredAttachment]) {
        let item = ConsoleChatItem(role: .user, kind: .message, text: trimmed, attachments: stored, delivered: false)
        items.append(item)
        let sentAt = ControlProtocol.iso8601(item.date)
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.message, messageID: item.id, text: trimmed,
                         attachments: stored.map(\.info), sentAt: sentAt)
        }
        changed()
    }

    /// 还在聊天里的计划卡片，按计划编号；同一个编号发过几次的取最近那张。
    var planCards: [String: (itemID: String, plan: ConsolePlanCard)] {
        items.reduce(into: [:]) { found, item in if let plan = item.plan { found[plan.planID] = (item.id, plan) } }
    }

    /// 某张卡片上的某一项。
    func planItem(itemID: String, key: String) -> ConsolePlanItem? {
        items.first { $0.id == itemID }?.plan?.items.first { $0.key == key }
    }

    /// 点了计划卡片上的按钮。`edit` 带新措辞，`choose` 带选项。卡片已经过期、这一项已经处理过的不再发。
    /// 带选项的项只能按选项（不能直接批准），没有选项的项不能「选」。
    func planAction(itemID: String, key: String, action: ConsoleWire.PlanAction, option: String? = nil,
                    editedDraft: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == itemID }), let plan = items[index].plan,
              let planItem = plan.items.first(where: { $0.key == key }), ConsoleWire.isPlanItemKey(key) else { return }
        let current = items[index].itemStates?[key]?.status ?? ConsoleWire.ItemStatus.pending
        guard current == ConsoleWire.ItemStatus.pending else { return }
        switch action {
        case .approve:
            guard planItem.contested != true, !planItem.isChoice else { return }
        case .choose:
            guard planItem.contested != true, planItem.option(option) != nil else { return }
        case .skip, .edit:
            break
        }
        var draft: String?
        if action == .edit {
            let current = items[index].itemStates?[key]?.draft ?? planItem.draft ?? ""
            guard let edited = editedDraft, ConsoleDraftEdit.isSubmittable(edited, current: current) else { return }
            draft = edited.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var states = items[index].itemStates ?? [:]
        switch action {
        case .approve: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.approved)
        case .choose: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.approved, option: option)
        case .skip: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.skipped)
        // 改措辞不等于批准：这一项照样待批，只是草稿换了。
        case .edit: states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.pending, draft: draft)
        }
        let chosen = action == .choose ? option : nil
        items[index].itemStates = states
        if ConsoleQuestionCard.isQuestion(plan.planID) { return changed() }
        let actionID = String(UUID().uuidString.lowercased().prefix(16))
        let sentAt = ControlProtocol.iso8601(now())
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.planAction, messageID: itemID, text: draft,
                         planID: plan.planID, itemKey: key, action: action.rawValue, option: chosen, actionID: actionID,
                         sentAt: sentAt)
        }
        changed()
    }

    /// 不批准、也不按选项，自己写怎么处理这一项（卡片上的「其他」）。算这一项处理过了，答复记在这一项上，之后不能再按。
    /// 要选的项有争议时整组选项按不了，「其他」也一样；没有选项的项有争议时照收（它本来就只剩「其他 / 跳过」）。
    /// 已经处理过的项、空的答复不收（返回 false）。交给 Claude 的是一条普通消息，原因见 `ConsoleWire.planAnswerText`。
    /// 没有选项的项上写的想法**不算批准草稿**：Claude 照着改完草稿发一张新卡片待批，这一项「已转到新卡片」（说明在消息里）。
    @discardableResult
    func planAnswer(itemID: String, key: String, text: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == itemID }), let plan = items[index].plan,
              let planItem = plan.items.first(where: { $0.key == key }), ConsoleWire.isPlanItemKey(key),
              !(planItem.isChoice && planItem.contested == true),
              let answer = ConsoleWire.planAnswer(text) else { return false }
        let previous = items[index].itemStates?[key]
        guard (previous?.status ?? ConsoleWire.ItemStatus.pending) == ConsoleWire.ItemStatus.pending else { return false }
        var states = items[index].itemStates ?? [:]
        states[key] = ConsoleItemState(status: ConsoleWire.ItemStatus.approved, draft: previous?.draft, answer: answer)
        items[index].itemStates = states
        // 回答提问的卡片：答案由 `questionAnswers` 一起取，不是一条新消息。
        if ConsoleQuestionCard.isQuestion(plan.planID) {
            changed()
            return true
        }
        let messageID = ConsoleChatItem.newID()
        let message = ConsoleWire.planAnswerText(key: key, planID: plan.planID, answer: answer,
                                                 choice: planItem.isChoice)
        let sentAt = ControlProtocol.iso8601(now())
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.message, messageID: messageID, text: message, sentAt: sentAt)
        }
        changed()
        return true
    }

    /// 权限确认的回答。已经答过或作废的不再发。
    func answerPermission(itemID: String, allow: Bool) { answerPermission(itemID: itemID, allow ? .allow : .deny()) }

    func answerPermission(itemID: String, _ answer: AgentdApproval.Answer) {
        guard let index = items.firstIndex(where: { $0.id == itemID }), items[index].verdict == nil,
              let request = items[index].permission else { return }
        let behavior: String, feedback: String?
        switch answer {
        case .allow: (behavior, feedback) = ("allow", nil)
        case .allowForSession: (behavior, feedback) = ("allow_session", nil)
        case .deny(let text): (behavior, feedback) = ("deny", text)
        }
        items[index].verdict = behavior == "deny" ? "deny" : "allow"
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.permissionVerdict, text: feedback, requestID: request.requestID,
                         behavior: behavior)
        }
        changed()
    }

    // MARK: - 改 / 撤回自己发过的消息

    /// 这条消息还能不能改、撤回：用户自己的、没撤回过、没有正在交出去的。
    func canRevise(_ item: ConsoleChatItem) -> Bool {
        revisionBlocker(for: item) == nil
    }

    /// 把自己发过的一条消息改成 `text`。改出来和原来一样、是空的不改。
    func edit(messageID: String, text: String) throws {
        try revise(messageID: messageID, text: Self.trimmedMessage(text))
    }

    /// 撤回自己发过的一条消息：文字换成占位、附件删掉。
    func recall(messageID: String) throws {
        try revise(messageID: messageID, text: nil)
    }

    private func revisionBlocker(for item: ConsoleChatItem) -> ConsoleMessageRevisionError? {
        guard item.role == .user, item.kind == .message, item.recalled != true else { return .notRevisable }
        // 正在交过去的：改了撤了，交出去的还是原来的那段。
        return inFlight.contains(item.id) ? .handingOver : nil
    }

    /// 还排着：当场改掉 / 拿掉，会话永远看不到原来的。已经交出去了：另外告诉它（`message_revision`），还没说出去的那一条
    /// 换成最新的。
    private func revise(messageID: String, text: String?) throws {
        guard let index = items.firstIndex(where: { $0.id == messageID }) else { throw ConsoleMessageRevisionError.notRevisable }
        var item = items[index]
        if let blocker = revisionBlocker(for: item) { throw blocker }
        if let text, !ConsoleDraftEdit.isSubmittable(text, current: item.text) {
            throw ConsoleMessageRevisionError.unchanged
        }
        let taken = inbox.seq(ofMessage: messageID) == nil
        let original = item.text
        inbox.revise(message: messageID, text: text)
        if taken {
            inbox.remove { $0.kind == ConsoleWire.EventKind.messageRevision && $0.messageID == messageID }
            let sentAt = ControlProtocol.iso8601(now())
            inbox.enqueue { seq in
                ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.messageRevision, messageID: messageID, text: text,
                             action: text == nil ? ConsoleWire.MessageRevision.recall : ConsoleWire.MessageRevision.edit,
                             sentAt: sentAt, original: original)
            }
        }
        if item.receipt == ConsoleWire.Receipt.read { item.revisedAfterRead = true }
        if let text {
            item.text = text
            item.edited = true
        } else {
            for attachment in item.attachments { try? FileManager.default.removeItem(at: storage.url(for: attachment)) }
            item.attachments = []
            item.text = ConsoleCopy.recalledPlaceholder
            item.recalled = true
        }
        items[index] = item
        changed()
    }

    // MARK: - 排着的消息：引导 / 打断

    /// 能不能「插进这一轮」「打断」。
    func canSteer(_ item: ConsoleChatItem) -> Bool { steerBlocker(for: item) == nil }
    func canInterrupt(_ item: ConsoleChatItem) -> Bool { item.isQueued && !inFlight.contains(item.id) }

    private func steerBlocker(for item: ConsoleChatItem) -> ConsoleQueuedMessageError? {
        guard item.isQueued, !inFlight.contains(item.id) else { return .notQueued }
        // 会话停在审批上：加进去的话要等审批答完才看得到，等于没插。
        return isAwaitingPermission ? .awaitingAnswer : nil
    }

    /// 有还没答的权限确认、提问。
    var isAwaitingPermission: Bool {
        items.contains { $0.kind == .permission && $0.verdict == nil || isOpenQuestion($0) }
    }

    /// 把排着的一条加进正在做的这一轮。
    func steer(messageID: String) throws {
        guard let item = items.first(where: { $0.id == messageID }),
              let event = inbox.pending.first(where: { $0.kind == ConsoleWire.EventKind.message && $0.messageID == messageID }) else {
            throw ConsoleQueuedMessageError.notQueued
        }
        if let blocker = steerBlocker(for: item) { throw blocker }
        guard let steerTurn else { throw ConsoleQueuedMessageError.notRunning }
        inFlight.insert(messageID)
        changed()
        Task {
            do {
                try await steerTurn(event)
                complete([event])
                if let index = items.firstIndex(where: { $0.id == messageID }) { items[index].steered = true }
            } catch {
                // 这一轮正好结束了之类：照旧排着，随后照常交。
                inFlight.remove(messageID)
                note(ConsoleCopy.steerRefused)
            }
            changed()
        }
    }

    /// 停下正在做的这一轮，空下来以后照常把排着的交过去，一条一轮。
    func interrupt(messageID: String) throws {
        guard let item = items.first(where: { $0.id == messageID }), canInterrupt(item) else {
            throw ConsoleQueuedMessageError.notQueued
        }
        guard interruptTurn?() == true else { throw ConsoleQueuedMessageError.notRunning }
        note(ConsoleCopy.interrupted(agent: agentName))
    }

    /// 排着的消息上两个按钮此刻能不能按，写在记录上（`steerable` / `interruptible`）：两端界面都照着置灰，设备经远控同步到。
    private func refreshQueuedActions() {
        var copy = items
        for index in copy.indices {
            let queued = copy[index].isQueued
            let steerable: Bool? = queued ? steerBlocker(for: copy[index]) == nil : nil
            let interruptible: Bool? = queued ? canInterrupt(copy[index]) : nil
            if copy[index].steerable != steerable { copy[index].steerable = steerable }
            if copy[index].interruptible != interruptible { copy[index].interruptible = interruptible }
        }
        if copy != items { items = copy }
    }

    /// 换工具了：到现在为止的话是 `name` 说的。
    func attributeReplies(to name: String) {
        var copy = items
        for index in copy.indices where copy[index].role == .claude && copy[index].agent == nil { copy[index].agent = name }
        items = copy
        changed()
    }

    /// 系统提示。不发给会话。`key`：同一件事只说一次。
    func note(_ text: String, key: String? = nil) {
        guard claim(key) else { return }
        items.append(ConsoleChatItem(role: .system, kind: .status, text: text))
        changed()
    }

    func clearHistory() {
        for attachment in items.flatMap(\.attachments) { try? FileManager.default.removeItem(at: storage.url(for: attachment)) }
        items.removeAll()
        changed()
    }

    // MARK: - 会话这一侧（`BotDriver`）

    /// 用户做了、还没交给会话的事，按先后。
    var pendingEvents: [ConsoleEvent] { inbox.pending }

    /// 开始交这几件：期间不能改、不能撤回。没交成时 `release`，照旧排着。
    func hold(_ events: [ConsoleEvent]) {
        inFlight.formUnion(events.compactMap(\.messageID))
        refreshQueuedActions()
    }

    func release(_ events: [ConsoleEvent]) {
        inFlight.subtract(events.compactMap(\.messageID))
        refreshQueuedActions()
    }

    /// 交给会话了（或者不用交了）：从排队里拿掉，用户的消息标成已读。
    func complete(_ events: [ConsoleEvent]) {
        guard !events.isEmpty else { return }
        let seqs = Set(events.map(\.seq))
        inbox.remove { seqs.contains($0.seq) }
        inFlight.subtract(events.compactMap(\.messageID))
        setReceipt(ConsoleWire.Receipt.read, on: Set(events.compactMap { $0.kind == ConsoleWire.EventKind.message ? $0.messageID : nil }))
        refreshQueuedActions()
        scheduleSave()
    }

    /// 会话正忙：排着的消息标成「做完当前任务后查看」。
    func markQueued() {
        setReceipt(ConsoleWire.Receipt.queued, on: Set(inbox.pending.compactMap {
            $0.kind == ConsoleWire.EventKind.message && !inFlight.contains($0.messageID ?? "") ? $0.messageID : nil
        }))
    }

    /// 只改用户自己的消息；已读不退回排队。
    private func setReceipt(_ receipt: String, on ids: Set<String>) {
        guard !ids.isEmpty else { return }
        var copy = items
        for index in copy.indices where copy[index].role == .user && ids.contains(copy[index].id)
            && copy[index].receipt != ConsoleWire.Receipt.read {
            copy[index].receipt = receipt
            copy[index].delivered = true
        }
        guard copy != items else { return }
        items = copy
        refreshQueuedActions()
        scheduleSave()
    }

    /// 会话的 ID（换了会话就多一个）。
    func opened(session: String) {
        guard !session.isEmpty, sessionIDs.last != session else { return }
        sessionIDs.removeAll { $0 == session }
        sessionIDs.append(session)
        if sessionIDs.count > ConsoleChatArchive.sessionCapacity {
            sessionIDs.removeFirst(sessionIDs.count - ConsoleChatArchive.sessionCapacity)
        }
        scheduleSave()
    }

    func isPosted(_ key: String) -> Bool { posted.contains(key) }

    /// 第一次见到这件事为 true；没有编号的总是。
    private func claim(_ key: String?) -> Bool {
        guard let key else { return true }
        guard !posted.contains(key) else { return false }
        posted.append(key)
        if posted.count > ConsoleChatArchive.postedCapacity {
            posted.removeFirst(posted.count - ConsoleChatArchive.postedCapacity)
        }
        return true
    }

    /// 会话要一次权限。`id` 是审批的编号，答了以后 `pendingEvents` 里有对应的 `permission_verdict`。
    func postPermission(_ request: ConsolePermissionRequest) {
        guard !items.contains(where: { $0.permission?.requestID == request.requestID }) else { return }
        items.append(ConsoleChatItem(role: .claude, kind: .permission, text: request.description, permission: request))
        changed()
    }

    /// 会话问了几个问题：画成一张计划卡片（选项按钮、「其他」、「跳过」都现成，旧版设备也能答）。
    func postQuestion(_ card: ConsolePlanCard) {
        guard !items.contains(where: { $0.plan?.planID == card.planID }) else { return }
        items.append(ConsoleChatItem(role: .claude, kind: .plan, text: card.title, plan: card, itemStates: [:]))
        changed()
    }

    /// 提问的卡片上每一项都处理了：各项的状态。还没答完为 nil。
    func questionStates(_ planID: String) -> [String: ConsoleItemState]? {
        guard let item = items.last(where: { $0.plan?.planID == planID }), let plan = item.plan else { return nil }
        let states = item.itemStates ?? [:]
        return plan.items.allSatisfy { !ConsoleCopy.isPending(states[$0.key]?.status ?? ConsoleWire.ItemStatus.pending) } ? states : nil
    }

    /// 只留着还在等的审批与提问（`ids`）：别的失效了、在别处答过了，卡片收起。
    func retireApprovals(except ids: Set<String>) {
        var copy = items
        for index in copy.indices {
            if copy[index].kind == .permission, copy[index].verdict == nil, let id = copy[index].permission?.requestID,
               !ids.contains(id) {
                copy[index].verdict = "resolved"
            } else if let plan = copy[index].plan, ConsoleQuestionCard.isQuestion(plan.planID),
                      !ids.contains(ConsoleQuestionCard.approvalID(of: plan.planID)) {
                var states = copy[index].itemStates ?? [:]
                for item in plan.items {
                    switch states[item.key]?.status ?? ConsoleWire.ItemStatus.pending {
                    case ConsoleWire.ItemStatus.pending: states[item.key] = ConsoleItemState(status: ConsoleWire.ItemStatus.expired)
                    case ConsoleWire.ItemStatus.approved: states[item.key]?.status = ConsoleWire.ItemStatus.executed
                    default: break
                    }
                }
                copy[index].itemStates = states
            }
        }
        guard copy != items else { return }
        items = copy
        refreshQueuedActions()
        scheduleSave()
    }

    private func isOpenQuestion(_ item: ConsoleChatItem) -> Bool {
        guard let plan = item.plan, ConsoleQuestionCard.isQuestion(plan.planID) else { return false }
        return plan.items.contains { ConsoleCopy.isPending(item.itemStates?[$0.key]?.status ?? ConsoleWire.ItemStatus.pending) }
    }

    /// 会话投来的一条。`files` 是附件的内容。`key`：同一件事只放一次。
    @discardableResult
    func post(_ post: ConsolePost, files: [(name: String, mime: String?, data: Data)] = [], key: String? = nil) throws -> ConsoleChatItem? {
        guard key.map({ !posted.contains($0) }) ?? true else { return nil }
        let item = try apply(post, files: files)
        _ = claim(key)
        scheduleSave()
        return item
    }

    private func apply(_ post: ConsolePost, files: [(name: String, mime: String?, data: Data)]) throws -> ConsoleChatItem? {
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
            plan.items = plan.items.filter { ConsoleWire.isPlanItemKey($0.key) }.map { $0.normalizingOptions() }
            supersedeOlderCards(by: plan)
            let item = ConsoleChatItem(role: .claude, kind: .plan, text: post.text ?? plan.title, plan: plan, itemStates: [:])
            items.append(item)
            changed()
            return item
        case ConsoleWire.PostKind.cardUpdate:
            // 对不上的一律报错：错误是工具调用的结果，Claude 看得到。以前不吭声，Claude 以为改上了（2026-12-03 填错 plan_id，
            // 那一项在卡片上一直「已批准，待执行」）。
            guard let update = post.update else { throw ConsoleCardUpdateError.unknownPlan("") }
            guard let index = items.lastIndex(where: { $0.plan?.planID == update.planID }),
                  let plan = items[index].plan else { throw ConsoleCardUpdateError.unknownPlan(update.planID) }
            guard let itemIndex = plan.items.firstIndex(where: { $0.key == update.itemKey }) else {
                throw ConsoleCardUpdateError.unknownItem(update.itemKey, planID: update.planID,
                                                         keys: plan.items.map(\.key))
            }
            guard ConsoleWire.ItemStatus.all.contains(update.status) else {
                throw ConsoleCardUpdateError.unknownStatus(update.status)
            }
            var states = items[index].itemStates ?? [:]
            let previous = states[update.itemKey]
            // 按过的项（批准、选了、自己写了答复，或已经有了结果）不在原卡片上改回待批：要再定一次的发新卡片
            // （同一个键，旧的这项自动「已转到新卡片」）。以前改回待批，卡片上「选了…」「你的答复」底下按钮又亮起来，
            // 看着像没收下又让你重选（2026-12-16 用户报）。没人按过的项照旧能改回待批（解除「有争议」、换稿要用）。
            let previousStatus = previous?.status ?? ConsoleWire.ItemStatus.pending
            if update.status == ConsoleWire.ItemStatus.pending, previousStatus != ConsoleWire.ItemStatus.pending {
                throw ConsoleCardUpdateError.alreadyDecided(update.itemKey, planID: update.planID, status: previousStatus)
            }
            // 选项只认卡片上有的；没给就留着按下时记的那个。自己写的答复一直留着。
            let option = plan.items[itemIndex].option(update.option)?.id ?? previous?.option
            states[update.itemKey] = ConsoleItemState(status: update.status, note: update.note,
                                                      draft: update.draft ?? previous?.draft, option: option,
                                                      answer: previous?.answer)
            var item = items[index]
            item.itemStates = states
            if let contested = update.contested {
                item.plan?.items[itemIndex].contested = contested ? true : nil
            }
            items[index] = item
            changed()
            return items[index]
        default:
            return nil
        }
    }

    /// 新来一张卡片，老卡片上还没结果的项让位：
    /// - 新卡片用了同一个键的（Claude 把这件事挪到了新卡片上，或者重发）→ `superseded`，老卡片上的按钮收掉、批准不再算数；
    /// - 同一份计划（`planID` 相同）再发一次、新卡片里没有了的待批项 → `expired`。批准过的不动：Claude 可能还在做。
    /// 以前只看「同一份计划、一下都没按过的项」：换了 `planID` 的新卡片不管老卡片，老卡片上的「已批准，待执行」、
    /// 改过措辞的待批项一直挂着，分不清做没做（2026-12-04 用户报）。
    private func supersedeOlderCards(by plan: ConsolePlanCard) {
        let keys = Set(plan.items.map(\.key))
        for index in items.indices {
            guard let old = items[index].plan else { continue }
            var states = items[index].itemStates ?? [:]
            var touched = false
            for planItem in old.items {
                let previous = states[planItem.key]
                let status = previous?.status ?? ConsoleWire.ItemStatus.pending
                guard ConsoleWire.ItemStatus.isOpen(status) else { continue }
                let next: String
                if keys.contains(planItem.key) {
                    next = ConsoleWire.ItemStatus.superseded
                } else if old.planID == plan.planID, status == ConsoleWire.ItemStatus.pending {
                    next = ConsoleWire.ItemStatus.expired
                } else {
                    continue
                }
                states[planItem.key] = ConsoleItemState(status: next, note: previous?.note, draft: previous?.draft,
                                                        option: previous?.option, answer: previous?.answer)
                touched = true
            }
            if touched { items[index].itemStates = states }
        }
    }

    /// 某张卡片上某一项现在的状态。卡片或项不存在时 nil。
    func itemStatus(itemID: String, key: String) -> String? {
        guard let item = items.first(where: { $0.id == itemID }),
              item.plan?.items.contains(where: { $0.key == key }) == true else { return nil }
        return item.itemStates?[key]?.status ?? ConsoleWire.ItemStatus.pending
    }

    /// 取一个附件的内容。
    func attachmentData(_ id: String) throws -> (info: ConsoleAttachmentInfo, url: URL) {
        guard let stored = items.lazy.flatMap(\.attachments).first(where: { $0.info.id == id }) else {
            throw ConsoleAttachmentError.notFound
        }
        return (stored.info, storage.url(for: stored))
    }

    // MARK: - 内部

    private func changed() {
        refreshQueuedActions()
        onEvents?()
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

    /// bot 删掉了：连同聊天记录一起删，之后不再写盘。
    func removeFiles() {
        isRemoved = true
        storage.removeAll()
    }

    func saveNow() {
        guard !isRemoved else { return }
        try? storage.save(ConsoleChatArchive(items: items, inbox: inbox, sessionIDs: sessionIDs, posted: posted))
    }
}

/// 用户挑的文件变成聊天附件：先看大小（超过上限不读，免得把一整个视频读进内存），再读、再存进聊天的文件夹，
/// 都在主线程外。有一个不行就把这一趟已经存下的删掉（不留下没有消息引用的文件）。
nonisolated enum ConsoleAttachmentImport {
    /// 哪个文件、为什么不行（读不出 / 太大）。
    struct Failure: Error, Equatable {
        let name: String
        let reason: ConsoleAttachmentError
    }

    @concurrent
    static func store(_ urls: [URL], in storage: ConsoleChatStorage,
                      limit: Int64 = ConsoleWire.maxAttachmentBytes) async throws -> [ConsoleStoredAttachment] {
        var stored: [ConsoleStoredAttachment] = []
        do {
            for url in urls {
                stored.append(try storeOne(url, in: storage, limit: limit))
            }
        } catch {
            remove(stored, from: storage)
            throw error
        }
        return stored
    }

    static func remove(_ attachments: [ConsoleStoredAttachment], from storage: ConsoleChatStorage) {
        for attachment in attachments { try? FileManager.default.removeItem(at: storage.url(for: attachment)) }
    }

    private static func storeOne(_ url: URL, in storage: ConsoleChatStorage, limit: Int64) throws -> ConsoleStoredAttachment {
        let name = url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) > limit {
            throw Failure(name: name, reason: .tooLarge)
        }
        guard let data = try? Data(contentsOf: url) else { throw Failure(name: name, reason: .unreadable) }
        // 拿不到大小时读完再核一次。
        guard Int64(data.count) <= limit else { throw Failure(name: name, reason: .tooLarge) }
        do {
            return try storage.store(data, name: name, mime: nil)
        } catch ConsoleAttachmentError.tooLarge {
            throw Failure(name: name, reason: .tooLarge)
        }
    }
}

/// 改 / 撤回消息没做成（给人看的）。
nonisolated enum ConsoleMessageRevisionError: LocalizedError, Equatable {
    /// 不是自己的消息、已经撤回了、找不到了。
    case notRevisable
    /// 改出来和原来一样，或者是空的。
    case unchanged
    /// 正在交给会话。
    case handingOver

    var errorDescription: String? {
        switch self {
        case .handingOver:
            String(localized: "这条正在交出去，等一下再改或撤回", comment: "Bot 聊天：消息正在交给 Claude / Codex 时改 / 撤回它")
        case .notRevisable:
            String(localized: "这条消息不能再改或撤回了", comment: "控制台聊天：改 / 撤回消息失败")
        case .unchanged:
            String(localized: "内容没有变", comment: "控制台聊天：改消息时没改动")
        }
    }
}

/// 排着的消息上的「插进这一轮」「打断」做不成。
nonisolated enum ConsoleQueuedMessageError: LocalizedError, Equatable {
    /// 这条已经不在排队了（交出去了、撤回了、正在交）。
    case notQueued
    /// 没有在做的一轮。
    case notRunning
    /// 会话在等一个回答（没答的权限确认、提问）。
    case awaitingAnswer

    var errorDescription: String? {
        switch self {
        case .awaitingAnswer:
            String(localized: "有一个确认或问题还没答。先在卡片上答完，再插进这一轮。",
                   comment: "Bot 聊天：有没答的确认时按了「插进这一轮」")
        case .notQueued:
            String(localized: "这条消息已经不在排队了", comment: "控制台聊天：引导 / 打断时这条已经交给 Claude 了")
        case .notRunning:
            String(localized: "没有正在做的事可以打断", comment: "Bot 聊天：按「打断」时没有在做的一轮")
        }
    }
}

/// `card_update` 对不上卡片。说明是给 Claude 看的（工具调用的错误），所以用英文、不进文案目录。
nonisolated enum ConsoleCardUpdateError: LocalizedError, Equatable {
    case unknownPlan(String)
    case unknownItem(String, planID: String, keys: [String])
    case unknownStatus(String)
    /// 按过的项（或已经有了结果、转走、过期的项）不能在原卡片上改回待批。`status` 是它现在的状态。
    case alreadyDecided(String, planID: String, status: String)

    var errorDescription: String? {
        switch self {
        case .unknownPlan(let planID):
            "no plan card with plan_id \"\(planID)\" in this chat; nothing was updated. "
                + "Use the plan_id of the card the item is on."
        case .unknownItem(let key, let planID, let keys):
            "plan \"\(planID)\" has no item \"\(key)\" (its items: \(keys.joined(separator: ", "))); nothing was updated."
        case .unknownStatus(let status):
            "unknown status \"\(status)\"; use one of "
                + ConsoleWire.ItemStatus.all.sorted().joined(separator: ", ") + ". Nothing was updated."
        case .alreadyDecided(let key, let planID, let status):
            "item \"\(key)\" on plan \"\(planID)\" is no longer pending (status: \(status)), so it cannot go back to "
                + "pending on that card; nothing was updated. If it was pressed or answered and you acted on it, report "
                + "the outcome with executed / failed / skipped and a note. Put anything the maintainer must decide "
                + "again (a revised draft, a new choice) on a new card with send_plan_card: a new plan_id, the same key "
                + "\"\(key)\". uTerm marks the old item superseded."
        }
    }
}
