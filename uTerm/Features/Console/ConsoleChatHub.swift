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
    /// 桥接上一次 hello 报的信息。
    private(set) var bridge: ConsoleBridgeHello?
    /// 桥接最近一次来 poll / post 的时刻。
    private(set) var lastBridgeContact: Date?
    /// 最近一次来过之后还没到 `bridgeTimeout`：到点由 `contactExpiry` 翻成 false。只按时间算的话，过了时限没有任何
    /// 可观察的变化，桥接死了以后状态点和「正在等 Claude 连上」的横幅一直停在已连接。
    private(set) var isWithinContactWindow = false
    @ObservationIgnored private var contactExpiry: Task<Void, Never>?
    /// 正挂着等事件的 poll 个数。挂着就是连着。
    private(set) var waitingPolls = 0
    /// 控制台的 shell 被收掉之后（`bridgeEnded`）：新的桥接 hello 之前，来的 poll / post 都不算连上。
    @ObservationIgnored private var awaitsBridgeHello = false
    /// `bridgeEnded` 每次加一：之前挂着的 poll 回来时对不上，不动 `waitingPolls`、不算联系。
    @ObservationIgnored private var bridgeEpoch = 0
    /// Claude 自报的状态（`status` 投递），只显示用。
    private(set) var claudeStatus: String?

    @ObservationIgnored private var inbox: ConsoleInbox
    /// poll 交出去过的最大序号：桥接确认之前就可能已经拿到了（`revise` 据此判断排着的消息桥接手上有没有）。
    @ObservationIgnored private var servedThrough: Int64 = 0
    /// 这个控制台用过的 Claude Code 会话 ID（见 `ConsoleBridgeHello.session`）。Code 标签页的历史列表藏掉这些。
    private(set) var sessionIDs: [String] = []
    @ObservationIgnored private let storage: ConsoleChatStorage
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private let now: () -> Date
    /// 当前 App 包里自带的桥接脚本摘要（前 16 位 SHA-256 十六进制）。nil 表示不检查（如无资源文件或测试关闭）。
    @ObservationIgnored private let expectedBridgeDigest: String?
    /// 多久没来算断开（测试换成短的）。
    @ObservationIgnored private let contactTimeout: TimeInterval
    /// 往这个控制台的终端里敲 `/compact <留下什么>`（`ConsoleRuntime` 接上）。返回是否有终端可敲。
    @ObservationIgnored var typeCompact: ((String) -> Bool)?
    /// 往这个控制台的终端里敲一条引导的话（`ConsoleRuntime.typeSteer` 接上）：先粘贴、隔一会儿再按回车，**每一下之前**都
    /// 先问 `hold`（这一半由 hub 答，见 `steerHold`）再看终端本身，有一样不对就不按。返回做到了哪一步。
    @ObservationIgnored var typeSteer: ((String, @escaping @MainActor () -> ConsoleSteerHold?) async -> ConsoleSteerOutcome)?
    /// 在这个控制台的终端里按一下 Esc，停下 Claude 正在做的这一轮。返回是否有终端可按。
    @ObservationIgnored var interruptTurn: (() -> Bool)?
    /// 控制台的终端此刻停在等回答的提示上（OSC 7501 报 `blocked`、画面上是选项菜单）：这时按 Esc 等于拒绝。
    @ObservationIgnored var terminalAwaitsAnswer: (() -> Bool)?
    /// 要了引导、还没有结果的消息：等桥接回话，或者正在往终端里敲。这期间不能再要、不能改、不能撤回。
    private(set) var pendingSteers: Set<String> = []
    /// 按过「打断」之后多久之内不再按（`interruptHoldUntil`）。等 Claude 接手排着的消息（回执 `read`）之后再缓一会儿：
    /// 连着几下 Esc 会打断刚开始处理这条消息的那一轮，空闲时连按两下还会叫出 Claude Code 的回退菜单。
    nonisolated static let interruptPickupWait: TimeInterval = 10
    nonisolated static let interruptCooldown: TimeInterval = 2
    /// 这个时刻之前不再按「打断」。
    @ObservationIgnored private var interruptHoldUntil: Date?
    /// 按过「打断」、还没等到 Claude 接手排着的消息。
    @ObservationIgnored private var awaitsPickupAfterInterrupt = false
    @ObservationIgnored private var interruptRelease: Task<Void, Never>?
    /// 读 Claude Code 的会话状态（`~/.claude/sessions/<pid>.json` 的 `status`）。测试换成假的。
    @ObservationIgnored private let readClaudeStatus: (Int32) -> String?

    /// 多久没有 poll 算断开。比 `ConsoleWire.maxPollSeconds` 长一截：桥接回完一次马上再问，中间只隔几毫秒。
    nonisolated static let bridgeTimeout: TimeInterval = 75

    init(consoleID: UUID, storage: ConsoleChatStorage? = nil, now: @escaping () -> Date = Date.init,
         expectedBridgeDigest: String? = ConsoleRuntime.bundledBridgeDigest,
         bridgeTimeout: TimeInterval = ConsoleChatHub.bridgeTimeout,
         readClaudeStatus: @escaping (Int32) -> String? = ConsoleChatHub.claudeSessionStatus(pid:)) {
        self.consoleID = consoleID
        self.readClaudeStatus = readClaudeStatus
        self.storage = storage ?? ConsoleChatStorage(consoleID: consoleID)
        self.now = now
        self.expectedBridgeDigest = expectedBridgeDigest
        contactTimeout = bridgeTimeout
        let archive = self.storage.load()
        let start = Int64((now().timeIntervalSince1970 * 1000).rounded())
        baseRevision = start
        resetRevision = start
        revision = start
        items = archive.items
        inbox = archive.inbox
        sessionIDs = archive.sessionIDs ?? []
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

    var isBridgeConnected: Bool {
        if waitingPolls > 0 { return true }
        guard isWithinContactWindow, let lastBridgeContact else { return false }
        return now().timeIntervalSince(lastBridgeContact) < contactTimeout
    }

    /// 桥接来过（hello、poll、post）：记下时刻，到 `contactTimeout` 再看一次。
    private func noteBridgeContact() {
        guard !awaitsBridgeHello else { return }
        lastBridgeContact = now()
        if !isWithinContactWindow { isWithinContactWindow = true }
        contactExpiry?.cancel()
        let timeout = contactTimeout
        contactExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self else { return }
            self.isWithinContactWindow = false
        }
    }

    /// 控制台的 shell 被收掉了（停止、重新启动）：跑在里面的桥接跟着没了，当场算断开，不等 `contactTimeout`。
    /// 不然重新启动后的这段时间里状态一直是「Claude 已连上聊天」，新起的 Claude 在终端里等确认，手机上的控制台却
    /// 据此不开终端（`RemoteConsoleInfo.terminalAwaitingClaude`，2026-12-04 用户报），「还在运行旧版桥接」也收不掉。
    /// 之后要新的桥接 hello 才再算连上：旧桥接挂着的 poll 回来、它死之前又问了一次都不算。
    func bridgeEnded() {
        bridgeEpoch += 1
        awaitsBridgeHello = true
        contactExpiry?.cancel()
        contactExpiry = nil
        if waitingPolls != 0 { waitingPolls = 0 }
        if lastBridgeContact != nil { lastBridgeContact = nil }
        if isWithinContactWindow { isWithinContactWindow = false }
        // 桥接没了，等不到它回 `steer`；攒在它那里的消息、留在旧终端输入框里的那条也跟着没了。
        if !pendingSteers.isEmpty { pendingSteers.removeAll() }
        dropHeldMessages()
        releaseInterrupts()
    }

    /// 桥接（连同它攒着的消息）没了：还显示「排着」的、留在终端输入框里的，都记成没交给 Claude（要重新发送），
    /// 不然「插进这一轮 / 打断」一直挂在早就不存在的消息上，按了会打断新起的 Claude 在做的事。
    private func dropHeldMessages() {
        var copy = items
        for index in copy.indices where copy[index].isQueued || isTerminalDraft(copy[index]) {
            copy[index].receipt = nil
            copy[index].leftInTerminal = nil
            copy[index].dropped = true
        }
        guard copy != items else { return }
        items = copy
        changed()
    }

    /// 正在跑的桥接不是当前 App 包里的那一份（App 升级过，但 holder 里的 Claude 还在跑旧脚本）。
    /// 还没连上、或包里读不到脚本时不报。
    var isBridgeOutdated: Bool {
        guard isBridgeConnected, let bridge, let expected = expectedBridgeDigest else { return false }
        return bridge.digest != expected
    }

    /// 还没被 Claude 取走的消息数（桥接不在时排着的）。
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

    // MARK: - 改 / 撤回自己发过的消息

    /// 这条消息还能不能改、撤回：用户自己的、没撤回过的；Claude 那边已经拿到了的，要桥接认 `message_revision`。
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
        // 正在插进这一轮（等桥接回话、正在往终端里敲）：改了撤了，敲进去的还是原来的那段。
        if pendingSteers.contains(item.id) { return .steering }
        if isTakenByBridge(item.id), !ConsoleWire.bridgeHandlesRevisions(bridge?.version) { return .bridgeTooOld }
        return nil
    }

    /// 桥接手上有（或可能有）这条：确认收到了，或者 poll 已经交出去了。
    private func isTakenByBridge(_ messageID: String) -> Bool {
        guard let seq = inbox.seq(ofMessage: messageID) else { return true }
        return seq <= servedThrough
    }

    /// 桥接还没拿到：在排队里当场改掉 / 拿掉，Claude 永远看不到原来的。已经拿到了：发 `message_revision`，
    /// 桥接还攒着就改掉，交给 Claude 了就另外告诉它（见桥接的 `apply_revision`）。
    private func revise(messageID: String, text: String?) throws {
        guard let index = items.firstIndex(where: { $0.id == messageID }) else { throw ConsoleMessageRevisionError.notRevisable }
        var item = items[index]
        if let blocker = revisionBlocker(for: item) { throw blocker }
        if let text, !ConsoleDraftEdit.isSubmittable(text, current: item.text) {
            throw ConsoleMessageRevisionError.unchanged
        }
        let taken = isTakenByBridge(messageID)
        inbox.revise(message: messageID, text: text)
        if taken {
            let sentAt = ControlProtocol.iso8601(now())
            inbox.enqueue { seq in
                ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.messageRevision, messageID: messageID, text: text,
                             action: text == nil ? ConsoleWire.MessageRevision.recall : ConsoleWire.MessageRevision.edit,
                             sentAt: sentAt)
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

    /// 能不能「插进这一轮」：排着、没带附件（附件敲不进终端）、桥接认引导（7 起，报了 Claude 的进程号）、没在等结果、
    /// 终端的输入框里没留着上次没发出的一条、没有等着答的权限确认。
    func canSteer(_ item: ConsoleChatItem) -> Bool { steerBlocker(for: item) == nil }

    /// 能不能「打断」。
    func canInterrupt(_ item: ConsoleChatItem) -> Bool { interruptBlocker(for: item) == nil }

    private func steerBlocker(for item: ConsoleChatItem) -> ConsoleQueuedMessageError? {
        guard item.isQueued, !pendingSteers.contains(item.id) else { return .notQueued }
        guard item.attachments.isEmpty else { return .hasAttachments }
        guard ConsoleWire.bridgeHandlesSteering(bridge?.version), bridge?.claudePid != nil else { return .bridgeTooOld }
        if hasTerminalDraft { return .terminalHasDraft }
        if isAwaitingPermission { return .awaitingAnswer }
        return nil
    }

    private func interruptBlocker(for item: ConsoleChatItem) -> ConsoleQueuedMessageError? {
        guard item.isQueued else { return .notQueued }
        if isAwaitingPermission { return .awaitingAnswer }
        if let until = interruptHoldUntil, now() < until { return .justInterrupted }
        return nil
    }

    /// 聊天里有还没答的权限确认，而且它之后 Claude 没有接过用户的消息（接过就说明那个提示早已过去，只是终端那边答的、
    /// 卡片没收起来）。这时 Claude 多半停在终端的确认框上：按 Esc 等于拒绝，敲字会落进框里。
    /// 过时的卡片也会拦住；在卡片上答一下就放开（终端那边答过的，Claude Code 丢掉晚到的回答）。
    var isAwaitingPermission: Bool {
        let lastRead = items.lastIndex { $0.role == .user && $0.receipt == ConsoleWire.Receipt.read } ?? -1
        return items.indices.contains { index in
            index > lastRead && items[index].kind == .permission && items[index].verdict == nil
        }
    }

    /// 终端的输入框里留着「插进这一轮」粘贴进去、没有按回车的一条（用户还没在终端里发出或清掉）。
    /// 这期间不再往终端里敲任何东西（引导、`/compact`）：敲进去会和它拼成一段，回车把两样一起发出去。
    var hasTerminalDraft: Bool { items.contains(where: isTerminalDraft) }

    private func isTerminalDraft(_ item: ConsoleChatItem) -> Bool {
        item.leftInTerminal == true && item.receipt != ConsoleWire.Receipt.read && item.recalled != true
            && item.dropped != true
    }

    /// 把排着的一条插进 Claude 正在做的这一轮：请桥接把它拿出来（只有桥接知道 Claude 这时在干什么），桥接回 `steer`
    /// 后 App 敲进终端（`apply` 里的 `PostKind.steer`）。channel 消息中途送到会被 Claude Code 当成不可信的外部数据，
    /// 敲进终端的才算用户的话。
    func steer(messageID: String) throws {
        guard let item = items.first(where: { $0.id == messageID }) else { throw ConsoleQueuedMessageError.notQueued }
        if let blocker = steerBlocker(for: item) { throw blocker }
        pendingSteers.insert(messageID)
        let sentAt = ControlProtocol.iso8601(now())
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.messageSteer, messageID: messageID, sentAt: sentAt)
        }
        changed()
    }

    /// 停下 Claude 正在做的这一轮（终端里按一下 Esc）。Claude 空下来以后桥接照常把排着的交给它，一条一轮。
    /// 等着答的确认（聊天里的卡片、终端里的提示）还在时不按：那一下等于拒绝。按过之后一阵子不再按（`interruptPickupWait`）。
    func interrupt(messageID: String) throws {
        guard let item = items.first(where: { $0.id == messageID }) else { throw ConsoleQueuedMessageError.notQueued }
        if let blocker = interruptBlocker(for: item) { throw blocker }
        if terminalAwaitsAnswer?() == true { throw ConsoleQueuedMessageError.awaitingAnswer }
        guard interruptTurn?() == true else { throw ConsoleQueuedMessageError.notRunning }
        awaitsPickupAfterInterrupt = true
        holdInterrupts(for: Self.interruptPickupWait)
        note(String(localized: "已打断 Claude 正在做的事，排着的消息马上交给它",
                    comment: "控制台聊天：用户在排着的消息上按了「打断」，App 在终端里按了 Esc"))
    }

    private func holdInterrupts(for seconds: TimeInterval) {
        interruptHoldUntil = now().addingTimeInterval(seconds)
        interruptRelease?.cancel()
        interruptRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.refreshQueuedActions()
        }
        refreshQueuedActions()
    }

    private func releaseInterrupts() {
        interruptRelease?.cancel()
        interruptRelease = nil
        interruptHoldUntil = nil
        awaitsPickupAfterInterrupt = false
        refreshQueuedActions()
    }

    private func applySteer(_ post: ConsolePost) -> ConsoleChatItem? {
        guard let id = post.replyTo, pendingSteers.contains(id),
              let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        guard post.status == ConsoleWire.Steer.steer else {
            pendingSteers.remove(id)
            let item = ConsoleChatItem(role: .system, kind: .status, text: ConsoleCopy.steerRefused(reason: post.reason))
            items.append(item)
            changed()
            return item
        }
        guard let typeSteer, items[index].recalled != true else {
            finishSteer(id, .notTyped(.terminalGone))
            return nil
        }
        let text = ConsoleWire.steerText(messageID: id, text: items[index].text)
        Task { [weak self] in
            let outcome = await typeSteer(text) { [weak self] in
                guard let self else { return .terminalGone }
                return self.steerHold()
            }
            self?.finishSteer(id, outcome)
        }
        return nil
    }

    /// 「插进这一轮」往终端里按每一下（粘贴、回车）之前，hub 这一半的核对：聊天里有没答的权限确认、Claude Code 自己记的
    /// 会话状态不是「在做这一轮」（停在确认上、这一轮结束了、读不到）——有一样就不按。终端画面那一半由 `ConsoleRuntime` 看。
    /// 桥接说可以敲的那一刻 Claude 在做主线那一轮（`busy`）；之后状态一变，回车就可能落进确认框、替用户答了它。
    func steerHold() -> ConsoleSteerHold? {
        if isAwaitingPermission { return .awaitingAnswer }
        guard let pid = bridge?.claudePid, let status = readClaudeStatus(pid) else { return .statusUnknown }
        switch status {
        case "busy": return nil
        case "waiting", "blocked": return .awaitingAnswer
        default: return .statusChanged
        }
    }

    private func finishSteer(_ id: String, _ outcome: ConsoleSteerOutcome) {
        pendingSteers.remove(id)
        let result: String
        switch outcome {
        case .sent:
            result = ConsoleWire.SteerResult.sent
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].receipt = ConsoleWire.Receipt.read
                items[index].steered = true
            }
        case .notTyped(let hold):
            result = ConsoleWire.SteerResult.kept
            items.append(ConsoleChatItem(role: .system, kind: .status, text: ConsoleCopy.steerNotTyped(hold)))
        case .leftInInput(let hold):
            result = ConsoleWire.SteerResult.pasted
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].receipt = nil
                items[index].leftInTerminal = true
            }
            items.append(ConsoleChatItem(role: .system, kind: .status, text: ConsoleCopy.steerLeftInTerminal(hold)))
        }
        inbox.enqueue { seq in
            ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.messageSteerResult, messageID: id, action: result)
        }
        changed()
    }

    /// 排着的消息上两个按钮此刻能不能按，写在记录上（`steerable` / `interruptible`）：两端界面都照着置灰，设备经远控同步到。
    private func refreshQueuedActions() {
        var copy = items
        for index in copy.indices {
            let queued = copy[index].isQueued
            let steerable: Bool? = queued ? steerBlocker(for: copy[index]) == nil : nil
            let interruptible: Bool? = queued ? interruptBlocker(for: copy[index]) == nil : nil
            if copy[index].steerable != steerable { copy[index].steerable = steerable }
            if copy[index].interruptible != interruptible { copy[index].interruptible = interruptible }
        }
        if copy != items { items = copy }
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
        // 换了一个桥接进程（终端里 /mcp 重连、Claude 重启了 MCP）：旧的攒着的消息跟着没了，同 `bridgeEnded`。
        // App 自己重启时 `bridge` 是 nil，接回的还是原来那个桥接，排着的照旧排着。
        let replaced = bridge?.pid != nil && hello.pid != nil && bridge?.pid != hello.pid
        bridge = hello
        if replaced {
            pendingSteers.removeAll()
            dropHeldMessages()
        }
        refreshQueuedActions()
        awaitsBridgeHello = false
        noteBridgeContact()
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
        noteBridgeContact()
        let cursor = inbox.normalizedCursor(cursor)
        acknowledge(through: cursor)
        var events = inbox.events(after: cursor)
        if events.isEmpty, waitSeconds > 0 {
            // 挂着的这段时间里 shell 可能被收掉（`bridgeEnded`）：回来时对不上就不算，也不把新桥接挂着的那次减掉。
            let epoch = bridgeEpoch
            let counted = !awaitsBridgeHello
            if counted { waitingPolls += 1 }
            await waitForEvent(seconds: min(waitSeconds, ConsoleWire.maxPollSeconds))
            if epoch == bridgeEpoch {
                if counted { waitingPolls -= 1 }
                noteBridgeContact()
            }
            events = inbox.events(after: cursor)
        }
        if let last = events.last?.seq { servedThrough = max(servedThrough, last) }
        return (events, events.last?.seq ?? cursor)
    }

    /// 桥接投来的一条。`files` 是随请求交来的内容（已经从 fd 读出来）。
    @discardableResult
    func post(_ post: ConsolePost, files: [(name: String, mime: String?, data: Data)]) throws -> ConsoleChatItem? {
        noteBridgeContact()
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
            // 对不上的一律报错：桥接把错误交给 Claude。以前不吭声，Claude 以为改上了（2026-12-03 填错 plan_id，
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
        case ConsoleWire.PostKind.receipt:
            applyReceipt(post.receipt)
            return nil
        case ConsoleWire.PostKind.steer:
            return applySteer(post)
        case ConsoleWire.PostKind.compact:
            guard let keep = ConsoleWire.compactInstructions(post.text) else { return nil }
            // 输入框里留着没发出的一条：敲进去会和它拼成一段，回车把两样一起发出去。
            if hasTerminalDraft {
                let item = ConsoleChatItem(role: .system, kind: .status, text: String(
                    localized: "Claude 想压缩上下文，但控制台终端的输入框里还留着没发出的一条，没有执行",
                    comment: "控制台聊天：Claude 要求压缩上下文，但「插进这一轮」粘贴的文字还在终端输入框里，没敲 /compact"))
                items.append(item)
                changed()
                return item
            }
            let typed = typeCompact?(keep) ?? false
            let text = typed
                ? String(localized: "Claude 在压缩上下文（已在终端里执行 /compact）",
                         comment: "控制台聊天：Claude 自己要求压缩上下文，App 替它在终端里敲了 /compact")
                : String(localized: "Claude 想压缩上下文，但控制台的终端不在，没有执行",
                         comment: "控制台聊天：Claude 要求压缩上下文，但这个控制台没有在跑的终端")
            let item = ConsoleChatItem(role: .system, kind: .status, text: text)
            items.append(item)
            changed()
            return item
        default:
            // 新版桥接的新种类：旧 App 不认，忽略，不报错（线格式只加不改）。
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

    /// 已读回执：只改用户自己的消息；已读不退回排队；不认识的状态不收。
    private func applyReceipt(_ receipt: ConsoleReceipt?) {
        guard let receipt, [ConsoleWire.Receipt.queued, ConsoleWire.Receipt.read].contains(receipt.state) else { return }
        let ids = Set(receipt.messageIDs)
        // 要了引导、桥接却照常交了（Claude 正好空下来）：不用再等它回 `steer`。
        if receipt.state == ConsoleWire.Receipt.read {
            pendingSteers.subtract(ids)
            // 打断之后 Claude 接手了排着的消息：新的一轮刚开始，再缓一会儿才让按（连着的 Esc 会打断它）。
            if awaitsPickupAfterInterrupt {
                awaitsPickupAfterInterrupt = false
                holdInterrupts(for: Self.interruptCooldown)
            }
        }
        var touched = false
        for index in items.indices where items[index].role == .user && ids.contains(items[index].id) {
            if items[index].receipt == ConsoleWire.Receipt.read || items[index].receipt == receipt.state { continue }
            items[index].receipt = receipt.state
            items[index].delivered = true
            touched = true
        }
        if touched { changed() }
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
        refreshQueuedActions()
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
    /// Claude 那边已经拿到了，但跑着的桥接是旧版，不认改 / 撤回。
    case bridgeTooOld
    /// 正在插进 Claude 这一轮（等桥接回话、正在往终端里敲）。
    case steering

    var errorDescription: String? {
        switch self {
        case .steering:
            String(localized: "这条正在插进 Claude 这一轮，等一下再改或撤回",
                   comment: "控制台聊天：插进这一轮还没有结果时改 / 撤回这条")
        case .notRevisable:
            String(localized: "这条消息不能再改或撤回了", comment: "控制台聊天：改 / 撤回消息失败")
        case .unchanged:
            String(localized: "内容没有变", comment: "控制台聊天：改消息时没改动")
        case .bridgeTooOld:
            String(localized: "Claude 已经拿到这条消息，控制台里跑的还是旧版桥接，改不了。在控制台的终端里输入 /mcp 重连 uterm-console 后再试。",
                   comment: "控制台聊天：桥接太旧，改 / 撤回不了已经交出去的消息")
        }
    }
}

/// 排着的消息上的「引导」「打断」做不成。
nonisolated enum ConsoleQueuedMessageError: LocalizedError, Equatable {
    /// 这条已经不在排队了（交给 Claude 了、撤回了、正在引导）。
    case notQueued
    /// 带附件的消息敲不进终端。
    case hasAttachments
    /// 控制台里跑的桥接不认引导。
    case bridgeTooOld
    /// 控制台的终端不在。
    case notRunning
    /// Claude 在等一个回答（聊天里没答的权限确认、终端里的提示）：这时按 Esc 等于拒绝，敲字会落进提示。
    case awaitingAnswer
    /// 刚按过「打断」，还没等到 Claude 接手排着的消息。
    case justInterrupted
    /// 终端的输入框里还留着上次粘贴、没有发出的一条。
    case terminalHasDraft

    var errorDescription: String? {
        switch self {
        case .awaitingAnswer:
            String(localized: "Claude 在等你回答一个确认（权限或问题）。先在卡片或终端里答完；这时打断会被当成拒绝。",
                   comment: "控制台聊天：有没答的确认时按了「打断」或「插进这一轮」")
        case .justInterrupted:
            String(localized: "刚打断过，等 Claude 接手排着的消息之后再试",
                   comment: "控制台聊天：连着按「打断」")
        case .terminalHasDraft:
            String(localized: "控制台终端的输入框里还留着上次粘贴、没有发出的一条。先到终端里发出或清掉它；已经清掉的话，撤回那条消息即可。",
                   comment: "控制台聊天：上次「插进这一轮」没按回车，文字还在终端输入框里")
        case .notQueued:
            String(localized: "这条消息已经不在排队了", comment: "控制台聊天：引导 / 打断时这条已经交给 Claude 了")
        case .hasAttachments:
            String(localized: "带附件的消息不能插进 Claude 正在做的这一轮，可以打断后再交", comment: "控制台聊天：引导带附件的消息")
        case .bridgeTooOld:
            String(localized: "控制台里跑的还是旧版桥接，不能插进这一轮。重启控制台后再试，或者先打断。",
                   comment: "控制台聊天：桥接太旧，不认引导")
        case .notRunning:
            String(localized: "控制台的终端不在", comment: "控制台聊天：打断 / 引导时控制台没有在跑的终端")
        }
    }
}

/// 「插进这一轮」往终端里按一下之前核到的不能按的原因。
nonisolated enum ConsoleSteerHold: Equatable, Sendable {
    /// Claude 在等一个回答：聊天里没答的权限确认、终端停在提示上、会话状态 `waiting` / `blocked`。
    case awaitingAnswer
    /// Claude 不在做这一轮了（会话状态不是 `busy`）。
    case statusChanged
    /// 读不到 Claude 的会话状态。
    case statusUnknown
    /// 控制台的终端不在了（停了、重启了）。
    case terminalGone
}

/// 「插进这一轮」敲到了哪一步（`ConsoleChatHub.typeSteer`）。
nonisolated enum ConsoleSteerOutcome: Equatable, Sendable {
    /// 粘贴、回车都按了。
    case sent
    /// 粘贴之前就核到不能按：终端里什么都没敲，这条照旧排着。
    case notTyped(ConsoleSteerHold)
    /// 粘贴进去了，回车之前核到不能按：文字留在终端的输入框里，等用户在那里发出或清掉。
    case leftInInput(ConsoleSteerHold)
}

extension ConsoleChatHub {
    /// Claude Code 给每个活着的会话写的 `~/.claude/sessions/<pid>.json` 里的 `status`（同桥接的 `claude_session_record`）。
    /// 文件不在、读不了、记的不是这个进程时 nil。
    nonisolated static func claudeSessionStatus(pid: Int32) -> String? {
        let url = SkillTarget.realHomeDirectoryURL.appending(path: ".claude/sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let recorded = record["pid"] as? Int, recorded != Int(pid) { return nil }
        return record["status"] as? String
    }
}

/// 「插进这一轮」没做成时聊天里那一句（只在 Mac 上生成，设备上看到的是记录里的文字）。
extension ConsoleCopy {
    /// 桥接说这时插不进去（`ConsoleWire.SteerBlock`；旧桥接不带原因）。这条照旧排着。
    static func steerRefused(reason: String?) -> String {
        switch reason ?? "" {
        case ConsoleWire.SteerBlock.prompt:
            String(localized: "Claude 正停在终端里等你回答（权限确认或问题），这条插不进去，等这一轮做完再交给它",
                   comment: "控制台聊天：插进这一轮失败，Claude 在终端里等一个回答（敲字会落进那个提示）")
        case ConsoleWire.SteerBlock.pickup:
            String(localized: "Claude 刚接到上一条消息、马上开始新的一轮，这条插不进去，接在它后面交给 Claude",
                   comment: "控制台聊天：插进这一轮失败，桥接刚把上一条交给 Claude、它还没接手")
        case ConsoleWire.SteerBlock.attachments:
            String(localized: "带附件的消息插不进这一轮，等这一轮做完再交给 Claude",
                   comment: "控制台聊天：插进这一轮失败，消息带附件")
        default:
            String(localized: "这时插不进 Claude 正在做的这一轮，这条照旧排着，等这一轮做完再交给它",
                   comment: "控制台聊天：插进这一轮失败，原因不明（旧版桥接不说原因）")
        }
    }

    /// 往终端里敲之前就核到不能敲：什么都没敲，这条照旧排着。
    static func steerNotTyped(_ hold: ConsoleSteerHold) -> String {
        switch hold {
        case .awaitingAnswer:
            String(localized: "Claude 正停在确认上（权限或问题），这条没有插进去，照旧排着，等这一轮做完再交给它",
                   comment: "控制台聊天：插进这一轮，往终端里敲之前发现 Claude 在等一个回答，没敲")
        case .statusChanged, .statusUnknown:
            String(localized: "Claude 这时已经不在做这一轮了，这条没有插进去，照旧排着",
                   comment: "控制台聊天：插进这一轮，往终端里敲之前发现 Claude 的状态变了，没敲")
        case .terminalGone:
            String(localized: "控制台的终端不在，这条没有插进去，照旧排着",
                   comment: "控制台聊天：插进这一轮，控制台的终端不在了，没敲")
        }
    }

    /// 粘贴进去了、回车之前核到不能按：文字留在终端的输入框里。
    static func steerLeftInTerminal(_ hold: ConsoleSteerHold) -> String {
        switch hold {
        case .awaitingAnswer:
            String(localized: "这条已经粘贴进控制台终端的输入框，但 Claude 这时停在确认上，没有替你按回车。先在终端里答完确认，再按回车发出这条，或者清掉它。你处理之前不会再往终端里敲别的。",
                   comment: "控制台聊天：插进这一轮，粘贴之后 Claude 停在了确认上，回车没按，文字留在终端输入框里")
        case .statusChanged, .statusUnknown, .terminalGone:
            String(localized: "这条已经粘贴进控制台终端的输入框，但这时 Claude 的状态变了，没有替你按回车。到终端里看一眼：要发就按回车，不要就清掉。你处理之前不会再往终端里敲别的。",
                   comment: "控制台聊天：插进这一轮，粘贴之后 Claude 的状态变了，回车没按，文字留在终端输入框里")
        }
    }
}

/// `card_update` 对不上卡片。说明是给 Claude 看的（经桥接变成工具调用的错误），所以用英文、不进文案目录。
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
