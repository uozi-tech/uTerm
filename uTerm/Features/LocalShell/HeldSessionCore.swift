import Foundation
import UPaneGroups

/// 连着一个 `uterm-holder` 的会话：attach、收发帧、收尾。本机 shell 和 SSH 两种后端共用。
///
/// `close()` 结束会话，`detach()` 只断开。退出原因分得开：holder 明说子进程退出了（`exited`）、
/// 被别的客户端接走（`replaced`）、连接断了（holder 没了）。这三种对终端来说都是这条会话到头了。
actor HeldSessionCore {
    nonisolated let output = TerminalByteOutput()
    nonisolated let exitStream: AsyncStream<Void>
    nonisolated let holderLink = HolderLink()
    private let exitContinuation: AsyncStream<Void>.Continuation

    private var connection: HolderConnection?
    private var replay: HolderReplay?
    private var childPID: Int32?
    private enum Teardown { case terminate, detach }
    /// 连接途中就被要求收尾时记在这，连上之后补做。
    private var teardown: Teardown?
    private var isFinished = false
    private var nextExecID = 1
    private var pendingExecs: [Int: CheckedContinuation<String, Error>] = [:]

    init() {
        (exitStream, exitContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    /// 子进程的进程号（已结束 / 未启动时 nil）。
    var pid: Int32? { childPID }
    var isConnected: Bool { connection != nil && !isFinished }
    var finished: Bool { isFinished }

    /// 接入 holder。返回 false = 接入途中已经被要求收尾，这条连接已经处理掉了。
    @discardableResult
    func attach(_ handle: FileHandle) async throws -> Bool {
        let (connection, replay) = try await openAttachment(handle)
        if let teardown {
            if teardown == .terminate { connection.send(HolderFrame(.terminate)) }
            connection.close()
            return false
        }
        self.replay = replay
        // 接回一个已经退出的 shell：holder 紧跟着回放就说退出了，`ended()` 可能先跑完，那时它手里还没有这条连接可关。
        // 最后一屏照样交出去。
        guard !isFinished else {
            connection.close()
            return true
        }
        self.connection = connection
        childPID = replay.hello.shellPID
        holderLink.install(connection)
        return true
    }

    private func openAttachment(_ handle: FileHandle) async throws -> (HolderConnection, HolderReplay) {
        let connection = HolderConnection(handle)
        let receiver = HolderSessionReceiver(output: output) { [weak self] in
            Task { await self?.ended() }
        } onChildReply: { [weak self] payload in
            Task { await self?.receiveChildReply(payload) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            receiver.onReplayFinished = { result in
                // 接入失败（如回包看不懂）时连接没人再持有，在这里关掉。
                if case .failure = result { connection.close() }
                continuation.resume(with: result.map { (connection, $0) })
            }
            connection.onFrame = { receiver.receive($0) }
            connection.onClosed = { receiver.connectionClosed() }
            connection.start()
            connection.send(HolderFrame(.hello))
            connection.send(HolderFrame(.attach))
            // holder 卡死不能把窗口一直挂在「正在启动」。超过之后连接关掉，走上面的失败路径。
            Task { [weak connection, weak receiver] in
                try? await Task.sleep(for: .seconds(15))
                guard receiver?.isReplayPending == true else { return }
                connection?.close()
            }
        }
    }

    func takeReplay() -> HolderReplay? {
        defer { replay = nil }
        return replay
    }

    /// 这次接入看到的 hello（`takeReplay` 之前有效）。
    var attachedHello: HolderHelloReply? { replay?.hello }

    func write(_ data: Data) {
        guard !isFinished else { return }
        connection?.send(HolderFrame(.input, payload: Array(data)))
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard !isFinished else { return }
        var writer = HolderByteWriter()
        writer.u16(cols)
        writer.u16(rows)
        connection?.send(HolderFrame(.resize, payload: writer.bytes))
    }

    func setAttributes(_ attributes: Data) {
        connection?.send(HolderFrame(.setAttributes, payload: Array(attributes)))
    }

    func send(_ frame: HolderFrame) {
        connection?.send(frame)
    }

    /// 在 `uterm-ssh` 手上那条连接上跑一条命令，返回 stdout。
    /// 没回音（对面是还不认识这个帧的旧 holder、命令挂住）就超时。
    func execOnChild(_ command: String, timeout: Duration) async throws -> String {
        guard !isFinished, let connection else { throw HeldExecFailure.unavailable }
        let id = nextExecID
        nextExecID += 1
        let payload = try JSONEncoder().encode(SSHBridgeMessage.exec(id: id, command: command))
        return try await withCheckedThrowingContinuation { continuation in
            pendingExecs[id] = continuation
            connection.send(HolderFrame(.childRequest, payload: Array(payload)))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finishExec(id, .failure(HeldExecFailure.timedOut))
            }
        }
    }

    private func finishExec(_ id: Int, _ result: Result<String, Error>) {
        pendingExecs.removeValue(forKey: id)?.resume(with: result)
    }

    private func receiveChildReply(_ payload: [UInt8]) {
        guard case .execResult(let id, let output)? = try? JSONDecoder().decode(SSHBridgeMessage.self, from: Data(payload))
        else { return }
        finishExec(id, output.map { .success($0) } ?? .failure(HeldExecFailure.commandFailed))
    }

    func close() {
        guard !isFinished else { return }
        teardown = .terminate
        connection?.send(HolderFrame(.terminate))
        shutDown()
    }

    func detach() {
        guard !isFinished else { return }
        teardown = .detach
        shutDown()
    }

    private func shutDown() {
        isFinished = true
        for continuation in pendingExecs.values { continuation.resume(throwing: HeldExecFailure.unavailable) }
        pendingExecs = [:]
        holderLink.install(nil)
        connection?.close()
        connection = nil
        childPID = nil
        output.finish()
        exitContinuation.finish()
    }

    private func ended() {
        guard !isFinished else { return }
        // 先 yield 再 finish：finish 之后 yield 是空操作，会话结束就没人知道了。
        exitContinuation.yield()
        shutDown()
    }
}

nonisolated enum HeldExecFailure: Error {
    case unavailable
    case timedOut
    case commandFailed
}

nonisolated enum HolderSessionFailure: LocalizedError {
    case disconnected
    case badReply

    var errorDescription: String? {
        switch self {
        case .disconnected: return String(localized: "终端辅助程序断开了连接")
        case .badReply: return String(localized: "终端辅助程序返回了无法识别的内容")
        }
    }
}

/// 收 holder 的帧：先攒回放，`replayEnd` 之后转成输出流。只在连接的队列上用。
nonisolated private final class HolderSessionReceiver: @unchecked Sendable {
    private let output: TerminalByteOutput
    private let onEnded: @Sendable () -> Void
    private let onChildReply: @Sendable ([UInt8]) -> Void
    var onReplayFinished: (@Sendable (Result<HolderReplay, Error>) -> Void)?

    private var hello: HolderHelloReply?
    private var checkpoint: HolderCheckpoint?
    private var collected: [UInt8] = []
    private var isLive = false

    /// 其它线程只用它判断要不要放弃，读到旧值也只是晚一拍。
    private let pendingLock = NSLock()
    private var pending = true
    var isReplayPending: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pending
    }

    init(output: TerminalByteOutput, onEnded: @escaping @Sendable () -> Void,
         onChildReply: @escaping @Sendable ([UInt8]) -> Void) {
        self.output = output
        self.onEnded = onEnded
        self.onChildReply = onChildReply
    }

    func receive(_ frame: HolderFrame) {
        // 不认识的帧忽略：旧 App 可能连着新 holder。
        guard let kind = frame.kind else { return }
        switch kind {
        case .helloReply:
            hello = HolderHelloReply(decoding: frame.payload)
        case .replayCheckpoint:
            checkpoint = HolderCheckpoint(decoding: frame.payload)
        case .output:
            if isLive {
                output.send(Data(frame.payload))
            } else {
                collected.append(contentsOf: frame.payload)
            }
        case .replayEnd:
            var reader = HolderByteReader(frame.payload)
            guard let hello, let checkpoint, let end = reader.u64() else {
                finishReplay(.failure(HolderSessionFailure.badReply))
                return
            }
            isLive = true
            finishReplay(.success(HolderReplay(hello: hello, checkpoint: checkpoint, output: collected, endOffset: end)))
            collected = []
        case .exited, .replaced:
            onEnded()
        case .childReply:
            onChildReply(frame.payload)
        case .hello, .attach, .input, .resize, .checkpoint, .setAttributes, .terminate, .redraw, .probe, .childRequest:
            break
        }
    }

    func connectionClosed() {
        if isReplayPending {
            finishReplay(.failure(HolderSessionFailure.disconnected))
        } else {
            onEnded()
        }
    }

    private func finishReplay(_ result: Result<HolderReplay, Error>) {
        pendingLock.lock()
        pending = false
        pendingLock.unlock()
        let finished = onReplayFinished
        onReplayFinished = nil
        finished?(result)
    }
}

// MARK: - 窗口布局

/// 窗口的终端布局（分屏方向与比例、每组的标签顺序、前台标签、活动组），标签记成会话 id。
///
/// 存进窗口里**每个**会话的 holder 归属：holder 是会话的真值，App 重启后谁活着就从谁那里读。布局一变就重写
/// 一遍，各份副本可能新旧不一（刚开的会话还没连上、写的那一刻某个 holder 正好没接上），恢复时取 `revision`
/// 最大的一份。
///
/// Code 窗格也在树里，记成它自己的 id（`CodeTabRecord.id`），它是什么、里面跑着哪些会话记在 `codeTabs`。
/// 这样旧版读到新版写的布局也不出事：更早的版本不认 `codeTabs`（不认识的键被忽略），树里那个 id 不是它手里的会话，
/// 照「布局里有、会话没了」丢掉；Code 里跑着的会话不在树里，照「布局里没有的会话」接在后面成普通终端标签页。
///
/// Code 是独立窗口之后，Code 窗口写的布局多一个 `windowRole`（`codeWindowRole`），树里只有 Code 窗格。还不认得它的版本
/// （Code 还是终端窗口里的标签页）照旧读：开成一个只有 Code 标签页的终端窗口，里面的会话一个不少。终端窗口写的布局里
/// 不再有 `codeTabs`。认得它的版本见 `HeldCodeWindowSplit`：Code 窗口的布局开回 Code 窗口；旧版写的、终端窗口里带着
/// Code 标签页的布局，Code 拆到那台主机的 Code 窗口，其余照旧回到终端窗口。
nonisolated struct HeldSessionLayout: Codable, Equatable, Sendable {
    /// 写下这份布局的时刻（Unix 秒）。
    var revision: Double
    /// 旧格式：一棵 VSCode 编辑组树。新版照写一份（每个标签的窗格依次排进一个组，`TerminalTabsSnapshot.legacyTree`），
    /// 给更早的版本读：它们按它接回会话，分屏丢掉、顺序不丢。新版读 `windowTabs`，没有才从它迁移。
    var tree: UPaneGroupsSnapshot<UUID>
    /// 新格式：窗口的标签条，每个标签一棵分屏树（`TerminalTabsModel`）。旧版写的没有。
    var windowTabs: TerminalTabsSnapshot<UUID>?
    /// 窗口的位置与大小。旧版写的、还没挂上窗口时写的没有。
    var window: HeldWindowFrame? = nil
    /// 窗口里的 Code 标签页（树里记着它们的 id）。旧版写的没有。
    var codeTabs: [CodeTabRecord]? = nil
    /// 整个窗口标签条的先后：每个标签记它第一个窗格的 id，SSH 与本机的混在一起（终端窗口里两种标签混排，
    /// 各自的 `windowTabs` 只记得自己那几个）。旧版写的、只有一种标签的窗口没有。
    var windowOrder: [UUID]? = nil
    /// 写下它的是哪种窗口：Code 窗口是 `codeWindowRole`；终端窗口、工作区窗口、旧版写的没有。
    var windowRole: String? = nil

    /// Code 窗口写的布局（`windowRole`）。
    static let codeWindowRole = "code"

    /// 是 Code 窗口写的。
    var isCodeWindow: Bool { windowRole == Self.codeWindowRole }

    init(revision: Double, tree: UPaneGroupsSnapshot<UUID>, window: HeldWindowFrame? = nil,
         codeTabs: [CodeTabRecord]? = nil) {
        self.revision = revision
        self.tree = tree
        self.windowTabs = nil
        self.window = window
        self.codeTabs = codeTabs
    }

    init(revision: Double, tabs: TerminalTabsSnapshot<UUID>, window: HeldWindowFrame? = nil,
         codeTabs: [CodeTabRecord]? = nil, windowOrder: [UUID]? = nil, windowRole: String? = nil) {
        self.revision = revision
        self.tree = tabs.legacyTree
        self.windowTabs = tabs
        self.window = window
        self.codeTabs = codeTabs
        self.windowOrder = windowOrder
        self.windowRole = windowRole
    }

    /// 窗口的标签：新版写的照原样，旧版写的从旧树迁移（每个窗格一个标签）。
    var tabs: TerminalTabsSnapshot<UUID> { windowTabs ?? TerminalTabsSnapshot(legacy: tree) }

    /// Code 那一段是别的版本写的、解不开时当没有：不连累整份布局（标签顺序和分屏照样还原，
    /// 里面的会话退回普通终端标签页）。标签条那一段同理，解不开就退回旧树。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(Double.self, forKey: .revision)
        tree = try container.decode(UPaneGroupsSnapshot<UUID>.self, forKey: .tree)
        windowTabs = try? container.decodeIfPresent(TerminalTabsSnapshot<UUID>.self, forKey: .windowTabs)
        window = try container.decodeIfPresent(HeldWindowFrame.self, forKey: .window)
        codeTabs = try? container.decodeIfPresent([CodeTabRecord].self, forKey: .codeTabs)
        windowOrder = try? container.decodeIfPresent([UUID].self, forKey: .windowOrder)
        windowRole = try? container.decodeIfPresent(String.self, forKey: .windowRole)
    }

    static func newest(_ layouts: some Sequence<HeldSessionLayout?>) -> HeldSessionLayout? {
        layouts.compactMap { $0 }.max { $0.revision < $1.revision }
    }
}

extension UPaneGroupsSnapshot {
    /// 窗口里标签的先后：组从左到右、从上到下（分屏的 `first` 一侧，即左 / 上，在前），组里按标签顺序。
    /// 远控按它给接入的设备排标签。树没引用到的组不算。
    nonisolated var tabOrder: [P] {
        func walk(_ node: Node) -> [P] {
            switch node {
            case .leaf(let index): groups.indices.contains(index) ? groups[index].tabs : []
            case .split(_, _, let first, let second): walk(first) + walk(second)
            }
        }
        return walk(root)
    }
}

extension UPaneGroupsModel {
    /// 每个组照 `order` 排：只在组里这些标签原来的位置之间换（`RemoteTabArrangement`），不在 `order` 里的、
    /// `id` 为 nil 的标签留在原处，不跨组。各组的前台标签与活动组不变，正看着的那个不会被切走。返回动没动。
    @discardableResult
    func arrangeTabs(by order: [UUID], id: (UPaneTab<Payload>) -> UUID?) -> Bool {
        let fronts = groupIDs.compactMap { group in groups[group]?.activeTab.map { (group: group, tab: $0.id) } }
        let activeGroup = activeGroupID
        var moved = false
        for groupID in groupIDs {
            guard let current = groups[groupID]?.tabs else { continue }
            let arranged = RemoteTabArrangement.arranged(current, order: order, sessionID: id).map(\.id)
            for (index, tabID) in arranged.enumerated() {
                guard let tabs = groups[groupID]?.tabs, tabs[index].id != tabID else { continue }
                reorderTab(tabID, before: tabs[index].id)
                moved = true
            }
        }
        guard moved else { return false }
        // `reorderTab` 会把挪动的标签切到前台：还回去，活动组最后还，它才是最终的活动组。
        for front in fronts.filter({ $0.group != activeGroup }) + fronts.filter({ $0.group == activeGroup }) {
            if let at = locateTab(front.tab) { activateTab(groupID: at.groupID, index: at.index) }
        }
        return true
    }
}

extension UPaneGroupsModel {
    /// 接回上次留下的会话：按布局放回原来的组和位置，布局里没有的（旧版写的归属、布局还没来得及写进去的会话）
    /// 按 `ids` 的顺序交给 `append`。只在模型还空着时套用布局，已经有标签的不动它们的位置。
    /// `id` 取标签的会话 id（SSH 终端的标签 id 与会话 id 不是同一个）。
    /// 返回是否套用了布局（模型原本空着）：说明这个窗口就是为接回开的，窗口位置也该照布局还原。
    ///
    /// `extras`：布局树里不是会话的标签（Code 标签页，`HeldSessionLayout.codeTabs`），由 `makeExtra` 开回来。
    /// 模型空着时和会话一样照布局放回原位；模型里已经有标签（工作区窗口的快照先放好了）时放到它在布局里的邻居旁边
    /// （`insertNearLayoutNeighbors`），不动已有标签的位置和前台。`makeExtra` 返回 nil 的不开。
    @discardableResult
    func adoptHeldSessions(_ ids: [UUID], layout: HeldSessionLayout?, id: (UPaneTab<Payload>) -> UUID?,
                           make: (UUID) -> UPaneTab<Payload>, append: (UUID) -> Void,
                           extras: [UUID] = [], makeExtra: (UUID) -> UPaneTab<Payload>? = { _ in nil }) -> Bool {
        let existing = Set(allTabs.compactMap(id))
        var remaining = ids.filter { !existing.contains($0) }
        let wantedExtras = Set(extras).subtracting(existing).subtracting(remaining)
        var remainingExtras = extras.filter { wantedExtras.contains($0) }
        var restoredActive: UUID?
        var applied = false
        if allTabs.isEmpty, let layout {
            let wanted = Set(remaining)
            var placed: Set<UUID> = []
            restore(layout.tree) { id -> UPaneTab<Payload>? in
                if wanted.contains(id), placed.insert(id).inserted { return make(id) }
                if wantedExtras.contains(id), placed.insert(id).inserted { return makeExtra(id) }
                return nil
            }
            remaining.removeAll { placed.contains($0) }
            remainingExtras.removeAll { placed.contains($0) }
            restoredActive = activeTab?.id
            applied = true
        }
        let fronts = groupIDs.compactMap { group in groups[group]?.activeTab.map { (group: group, tab: $0.id) } }
        let activeGroup = activeGroupID
        for id in remaining { append(id) }
        var insertedExtra = false
        for extra in remainingExtras {
            guard let tab = makeExtra(extra) else { continue }
            insertNearLayoutNeighbors(tab, layoutID: extra, layout: applied ? nil : layout, id: id)
            insertedExtra = true
        }
        if applied {
            // 补在后面的会话开进来时会抢成前台，把布局里的前台标签还回去。
            if !remaining.isEmpty || insertedExtra, let restoredActive, let at = locateTab(restoredActive) {
                activateTab(groupID: at.groupID, index: at.index)
            }
        } else if insertedExtra {
            // 插进已有标签之间的 Code 标签页不抢前台：各组的前台标签与活动组还回去（活动组最后还）。
            for front in fronts.filter({ $0.group != activeGroup }) + fronts.filter({ $0.group == activeGroup }) {
                if let at = locateTab(front.tab) { activateTab(groupID: at.groupID, index: at.index) }
            }
        }
        return applied
    }

    /// 把 `tab` 放到布局里它邻居的旁边：同一组里排在它前面、现在在场的最近一个之后；前面一个都不在场就放在后面
    /// 最近一个之前；整组都不在场（或者没有布局）就接在活动组末尾。
    private func insertNearLayoutNeighbors(_ tab: UPaneTab<Payload>, layoutID: UUID, layout: HeldSessionLayout?,
                                           id: (UPaneTab<Payload>) -> UUID?) {
        var present: [UUID: UUID] = [:]
        for existing in allTabs {
            if let layoutKey = id(existing), present[layoutKey] == nil { present[layoutKey] = existing.id }
        }
        let siblings = layout?.tree.groups.first { $0.tabs.contains(layoutID) }?.tabs ?? []
        let position = siblings.firstIndex(of: layoutID) ?? 0
        let before = siblings[..<min(position, siblings.count)].reversed().lazy.compactMap { present[$0] }.first
        let after = siblings.dropFirst(position + 1).lazy.compactMap { present[$0] }.first
        if let before, let at = locateTab(before) {
            openTab({ tab }, in: at.groupID)
            // `openTab` 接在组的末尾；邻居后面还有标签就挪到紧挨着邻居的那一格。
            if let tabs = groups[at.groupID]?.tabs, let index = tabs.firstIndex(where: { $0.id == before }),
               index + 1 < tabs.count, tabs[index + 1].id != tab.id {
                reorderTab(tab.id, before: tabs[index + 1].id)
            }
        } else if let after, let at = locateTab(after) {
            openTab({ tab }, in: at.groupID)
            reorderTab(tab.id, before: after)
        } else {
            openTab({ tab }, in: nil)
        }
    }
}

extension TerminalTabsModel {
    /// 远控给接入的设备排的标签顺序（会话 id）。`id` 为 nil 的窗格（Code 标签页、文件）不算。
    func paneOrder(id: (UPaneTab<Payload>) -> UUID?) -> [UUID] { panes.compactMap(id) }

    /// 照远控那边的顺序排标签：每个标签按它里面最靠前的那个会话在 `order` 里的位置排；不在 `order` 里的标签
    /// 留在原来的相对位置（排在它前面那个标签之后）。标签里的分屏不动，当前标签不变。返回动没动。
    @discardableResult
    func arrangeTabs(by order: [UUID], id: (UPaneTab<Payload>) -> UUID?) -> Bool {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let keyed = tabs.map { tab in (tab.id, tab.groups.allTabs.compactMap(id).compactMap { rank[$0] }.min()) }
        let ranked = keyed.filter { $0.1 != nil }
        let sortedRanked = ranked.sorted { $0.1! < $1.1! }.map(\.0)
        // 只在有名次的标签原来占的位置之间换，没有名次的原地不动。
        var slots = sortedRanked.makeIterator()
        let arranged = keyed.map { $0.1 == nil ? $0.0 : slots.next()! }
        guard arranged != tabs.map(\.id) else { return false }
        // 标签条可能和别的模型共用：只在本模型的标签占的位置之间换，别人的标签原地不动。
        let own = Set(arranged)
        var next = arranged.makeIterator()
        let target = strip.order.map { own.contains($0) ? next.next()! : $0 }
        let active = strip.activeID
        for (index, tabID) in target.enumerated().reversed() {
            strip.move(tabID, to: index + 1 < target.count ? .before(target[index + 1]) : .end)
        }
        strip.activeID = active
        return true
    }

    /// 接回上次留下的会话（同 `UPaneGroupsModel.adoptHeldSessions` 的约定）：模型空着时照布局放回标签与分屏，
    /// 布局里没有的会话交给 `append`（各开一个标签），Code 标签页（`extras`）由 `makeExtra` 开回来。
    /// 模型里已经有标签时，补进来的 Code 标签页开在布局里排在它前面、现在在场的那个会话所在的标签后面，不抢当前标签。
    /// 返回是否套用了布局（模型原本空着）。
    @discardableResult
    func adoptHeldSessions(_ ids: [UUID], layout: HeldSessionLayout?, id: (UPaneTab<Payload>) -> UUID?,
                           make: (UUID) -> UPaneTab<Payload>, append: (UUID) -> Void,
                           extras: [UUID] = [], makeExtra: (UUID) -> UPaneTab<Payload>? = { _ in nil }) -> Bool {
        let existing = Set(panes.compactMap(id))
        var remaining = ids.filter { !existing.contains($0) }
        let wantedExtras = Set(extras).subtracting(existing).subtracting(remaining)
        var remainingExtras = extras.filter { wantedExtras.contains($0) }
        var applied = false
        if isEmpty, let layout {
            let wanted = Set(remaining)
            var placed: Set<UUID> = []
            restore(layout.tabs) { id -> UPaneTab<Payload>? in
                if wanted.contains(id), placed.insert(id).inserted { return make(id) }
                if wantedExtras.contains(id), placed.insert(id).inserted { return makeExtra(id) }
                return nil
            }
            remaining.removeAll { placed.contains($0) }
            remainingExtras.removeAll { placed.contains($0) }
            applied = true
        }
        let active = strip.activeID
        for id in remaining { append(id) }
        let order = layout?.tabs.paneOrder ?? []
        for extra in remainingExtras {
            guard let tab = makeExtra(extra) else { continue }
            var present: [UUID: UUID] = [:]
            for pane in panes {
                if let key = id(pane), present[key] == nil { present[key] = pane.id }
            }
            let position = order.firstIndex(of: extra) ?? 0
            let before = order[..<min(position, order.count)].reversed().first { present[$0] != nil }
                .flatMap { present[$0] }
            openPane(tab, after: before.flatMap { tabID(ofPane: $0) } ?? tabs.last?.id)
        }
        // 补进来的标签不抢前台：布局里（或原来）的当前标签还回去。
        if let active, !remaining.isEmpty || !remainingExtras.isEmpty { strip.activeID = active }
        return applied
    }
}

/// 退出 App 时把各窗口还攒着没写的布局写出去（`TerminalQuitPolicy.applicationWillTerminate`）。
/// 写布局的地方是泛型的，这里只记一个「立刻写」的入口。
@MainActor
enum HeldLayoutWriters {
    private static var flushers: [ObjectIdentifier: () -> Void] = [:]

    static func add(_ writer: AnyObject, flush: @escaping () -> Void) {
        flushers[ObjectIdentifier(writer)] = flush
    }

    static func remove(_ writer: AnyObject) {
        flushers[ObjectIdentifier(writer)] = nil
    }

    /// 同步写完才返回：之后 holder 的连接就要断了。
    static func flushPending() {
        for flush in Array(flushers.values) { flush() }
    }
}

/// 布局一变（重排、拆分、跨组拖动、关标签、拖分隔条、切前台标签、窗口挪动或改大小）就把新布局交给 `write`。
/// 拖分隔条每帧都在变，攒一小会儿再写；退出 App 时攒着的那份立刻写（`HeldLayoutWriters.flushPending`）。
@MainActor
final class HeldLayoutWriter {
    private let delay: Duration
    /// 此刻的标签与分屏（标签记成会话 id）。返回 nil = 模型已经没了，不再写。观察时读它。
    private let tabs: @MainActor () -> TerminalTabsSnapshot<UUID>?
    private let write: @MainActor (HeldSessionLayout) -> Void
    /// 窗口里的 Code 此刻的样子（跑着哪些会话、看着哪一个）。它们变了也要重写：观察时一并读。
    private let codeTabs: @MainActor () -> [CodeTabRecord]
    private var pending: Task<Void, Never>?
    /// 布局变了、还没写。变化的那一刻就记下（观察回调里同步），不等攒批任务排上：⌘Q 可能就在下一刻。
    private var isDirty = false
    private var isStopped = false
    /// 窗口最近的位置（`HeldWindowTracker` 报来）。
    private var window: HeldWindowFrame?
    /// 整个窗口标签条的先后（`HeldSessionLayout.windowOrder`）。终端窗口把 SSH 与本机两边接起来时给；变了也要重写。
    var windowOrder: (@MainActor () -> [UUID]?)? {
        didSet {
            isDirty = true
            changed()
        }
    }
    /// 窗口的角色（`HeldSessionLayout.windowRole`）。Code 窗口建好时给。
    var windowRole: String? {
        didSet {
            guard windowRole != oldValue else { return }
            isDirty = true
            changed()
        }
    }

    /// `id` 返回 nil 的窗格（文件预览）不进布局。
    convenience init<Payload>(tabs model: TerminalTabsModel<Payload>, delay: Duration = .milliseconds(300),
                              id: @escaping (UPaneTab<Payload>) -> UUID?,
                              codeTabs: @escaping @MainActor () -> [CodeTabRecord] = { [] },
                              write: @escaping @MainActor (HeldSessionLayout) -> Void) {
        self.init(delay: delay, tabs: { [weak model] in model?.snapshot(id) }, codeTabs: codeTabs, write: write)
    }

    /// 旧的编辑组树（还没换成标签条的窗口）：写成每个窗格一个标签。
    convenience init<Payload>(groups: UPaneGroupsModel<Payload>, delay: Duration = .milliseconds(300),
                              id: @escaping (UPaneTab<Payload>) -> UUID?,
                              codeTabs: @escaping @MainActor () -> [CodeTabRecord] = { [] },
                              write: @escaping @MainActor (HeldSessionLayout) -> Void) {
        self.init(delay: delay, tabs: { [weak groups] in
            groups.map { TerminalTabsSnapshot(legacy: $0.snapshot(id)) }
        }, codeTabs: codeTabs, write: write)
    }

    init(delay: Duration, tabs: @escaping @MainActor () -> TerminalTabsSnapshot<UUID>?,
         codeTabs: @escaping @MainActor () -> [CodeTabRecord], write: @escaping @MainActor (HeldSessionLayout) -> Void) {
        self.delay = delay
        self.tabs = tabs
        self.codeTabs = codeTabs
        self.write = write
        observe()
        HeldLayoutWriters.add(self) { [weak self] in self?.flushPending() }
    }

    isolated deinit {
        HeldLayoutWriters.remove(self)
    }

    /// 窗口关了。`flushingPending`：退出 App 途中窗口跟着关，攒着的那份先写掉，不丢最后一次改动。
    func stop(flushingPending: Bool = false) {
        if flushingPending { flushPending() }
        isStopped = true
        pending?.cancel()
        pending = nil
        HeldLayoutWriters.remove(self)
    }

    /// 窗口挪了、改了大小或成了前台。
    func noteWindow(_ frame: HeldWindowFrame) {
        guard frame != window, !isStopped else { return }
        window = frame
        isDirty = true
        schedule()
    }

    /// 还有攒着没写的就立刻写。
    func flushPending() {
        guard isDirty else { return }
        flush()
    }

    /// `id` 返回 nil 的标签（文件预览）不进布局。
    private func flush() {
        pending?.cancel()
        pending = nil
        isDirty = false
        guard !isStopped, let tabs = tabs() else { return }
        let codeTabs = codeTabs()
        write(HeldSessionLayout(revision: Date().timeIntervalSince1970, tabs: tabs, window: window,
                                codeTabs: codeTabs.isEmpty ? nil : codeTabs, windowOrder: windowOrder?(),
                                windowRole: windowRole))
    }

    private func observe() {
        guard !isStopped else { return }
        withObservationTracking {
            _ = tabs()
            _ = codeTabs()
            _ = windowOrder?()
        } onChange: { [weak self] in
            // 布局模型只在主线程上改，回调同步跑在改它的那一刻。
            MainActor.assumeIsolated { self?.isDirty = true }
            Task { @MainActor in self?.changed() }
        }
    }

    private func changed() {
        guard !isStopped else { return }
        observe()
        schedule()
    }

    private func schedule() {
        pending?.cancel()
        pending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
}
