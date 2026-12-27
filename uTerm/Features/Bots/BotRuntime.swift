import Foundation
import Observation

/// 全部 bot 怎么跑：每个 bot 一份聊天（`ConsoleChatHub`）和一个接着它的 `BotDriver`；会话在常驻的 `agentd` 里（`AgentdHost`），
/// App 退出、更新都不打断，下次打开接回来。
@MainActor
@Observable
final class BotRuntime {
    static let shared = BotRuntime(store: .shared, environment: .live)

    enum State: Equatable {
        /// 用户停掉了。
        case stopped
        case starting
        /// 随时能接话（包括正在做事）。
        case running
        /// 会话正在别处开着（多半是还在跑的旧控制台）：等它结束再接。
        case occupied
        case failed(String)
    }

    /// 和外面打交道的几样；测试换成假的。
    struct Environment {
        var host: AgentdHost
        /// 包里带着执行程序。
        var isAvailable: @MainActor () -> Bool
        /// 这个会话是不是正被别的进程写着。
        var use: @MainActor (AgentSessionUse.Target) async -> AgentSessionUse
        /// 读会话要发的一个文件（在沙盒外）。
        var readFile: @MainActor (String) async throws -> Data
        /// 用户发的附件拷到哪，会话在沙盒外读得到。
        var attachments: @MainActor (UUID) -> URL
        /// 这个 uTerm 管不管 bot（`BotOwnership`）：同时开着两个时只有一个管。
        var isOwner: @MainActor () -> Bool = { true }
        /// 占着会话时隔多久再看一次。
        var occupiedPoll: Duration = .seconds(5)

        static var live: Environment {
            Environment(
                host: CodeTabChatHost.live.host,
                isAvailable: { CodeTabChatHost.live.isAvailable() },
                use: { target in
                    // Claude Code 自己登记着在跑的会话；别的看进程。
                    if target.tool == .claude, let live = try? await ClaudeHistorySource(provider: RemoteMacFileProvider.localShellAgent()).liveSessions(),
                       let mine = live.first(where: { $0.sessionID.lowercased() == target.sessionID.lowercased() }) { return .open(.init(pid: mine.pid)) }
                    return await CodeTabChatHost.live.use(target)
                },
                readFile: { path in
                    let files = RemoteMacFileProvider.localShellAgent()
                    let info = try await files.stat(path)
                    guard info.size <= ConsoleWire.maxAttachmentBytes else { throw BotTools.Failure("file too large (max 50 MB): \(path)") }
                    return try await files.download(remotePath: path)
                },
                // `~/.claude/` 在沙盒的读写例外里；沿用旧版控制台收附件的地方。
                attachments: { id in
                    SkillTarget.realHomeDirectoryURL
                        .appending(path: ".claude/channels/uterm/\(id.uuidString.lowercased())/inbox", directoryHint: .isDirectory)
                },
                isOwner: { ownership.isHeld })
        }

        static let ownership = BotOwnership(path: URL.applicationSupportDirectory.appending(path: "uTerm/bots.lock").path)
    }

    @ObservationIgnored let store: BotStore
    @ObservationIgnored let environment: Environment
    @ObservationIgnored private let makeHub: (UUID) -> ConsoleChatHub
    /// 建一个 bot 时现建，读它不算变化。
    @ObservationIgnored private var hubs: [UUID: ConsoleChatHub] = [:]
    @ObservationIgnored private var drivers: [UUID: BotDriver] = [:]
    @ObservationIgnored private var didStart = false
    /// 界面画廊直接指定状态。
    var catalogStates: [UUID: State] = [:]

    init(store: BotStore, environment: Environment, makeHub: @escaping (UUID) -> ConsoleChatHub = { ConsoleChatHub(consoleID: $0) }) {
        self.store = store
        self.environment = environment
        self.makeHub = makeHub
    }

    // MARK: 查询

    func hub(for id: UUID) -> ConsoleChatHub? { driver(for: id)?.hub }

    func driver(for id: UUID) -> BotDriver? {
        guard let profile = store.profile(id) else { return nil }
        if let driver = drivers[id] { return driver }
        let hub = hubs[id] ?? makeHub(id)
        hubs[id] = hub
        hub.agentName = profile.tool.agentName
        let driver = BotDriver(id: id, hub: hub, store: store, environment: environment)
        drivers[id] = driver
        return driver
    }

    func state(for id: UUID) -> State { catalogStates[id] ?? driver(for: id)?.state ?? .stopped }

    // MARK: 起停

    /// App 启动时：把旧控制台迁过来，有 bot 就连上 `agentd`，把离开时跑着的接回来。
    func startIfNeeded() {
        guard !didStart, !BackgroundLaunchMode.isRunningInTestHost else { return }
        didStart = true
        Environment.ownership.take { [self] isMine in
            guard isMine else {
                AppLogger.notice("另一个 uTerm 正在管 bot，等它退出", category: "bots")
                return startAll() // 只写上原因，不去连。
            }
            BotMigration.run(store: store)
            startAll()
        }
    }

    func startAll() {
        for profile in store.profiles { driver(for: profile.id)?.activate() }
    }

    /// 存一个新的，把开场白当第一句话说出去。
    func create(_ profile: BotProfile) {
        store.upsert(profile)
        driver(for: profile.id)?.activate()
        sayStartPrompt(profile)
    }

    /// 正在做事、等着你批准时不能换工具：做到一半的、等着的都会丢。
    func canChangeTool(of id: UUID) -> Bool {
        guard let driver = driver(for: id) else { return true }
        return !driver.isWorking && !driver.hub.isAwaitingPermission && driver.hub.inFlight.isEmpty
    }

    /// 改了设置：换了工具或目录就换会话，别的从下一句起生效。
    func save(_ profile: BotProfile) {
        guard let old = store.profile(profile.id) else { return create(profile) }
        var saved = profile
        // 编辑面板开着的这会儿会话 ID、停没停可能变了，以现在的为准。
        saved.isStopped = old.isStopped
        (saved.sessionID, saved.parked, saved.carry, saved.joinedAt) = (old.sessionID, old.parked, old.carry, old.joinedAt)
        saved.approvalSource = .settled // 编辑面板里看得到，存下去就是定了。
        // 编辑面板开着的这会儿忙起来了：别的照存，工具不换。
        if saved.tool != old.tool, !canChangeTool(of: saved.id) { (saved.tool, saved.model, saved.effort) = (old.tool, old.model, old.effort) }
        let continues = saved.continuesSession(of: old)
        if !continues { saved.takeOver(from: old, at: Date()) }
        store.upsert(saved)
        guard let driver = driver(for: saved.id) else { return }
        if saved.tool != old.tool { driver.hub.attributeReplies(to: old.tool.agentName) }
        if saved.tool != old.tool, let carry = saved.carry {
            let count = BotPrompt.carried(driver.hub.items, carry: carry)?.count ?? 0
            driver.hub.note(BotCopy.changedTool(to: saved.tool, resumes: saved.sessionID != nil, carrying: count))
        }
        driver.hub.agentName = saved.tool.agentName
        if !continues { driver.reset() } else if saved.runsAlone != old.runsAlone { driver.setRunsAlone(saved.runsAlone == true, start: saved.runsAlone == true) } else if saved.approvalMode != old.approvalMode || saved.model != old.model || saved.effort != old.effort { driver.optionsChanged() }
        driver.settledApproval()
    }

    /// 用户开、关自动运行。打开就是要它现在开工；到了上限停下的，再开一次就接着。
    func setRunsAlone(_ isOn: Bool, for id: UUID) {
        store.update(id) { $0.runsAlone = isOn }
        driver(for: id)?.setRunsAlone(isOn, start: isOn)
    }

    func start(_ id: UUID) {
        store.update(id) { $0.isStopped = false }
        driver(for: id)?.activate()
    }

    /// 停下正在做的，之后的消息排着。会话留着，再启动接着聊。
    func stop(_ id: UUID) {
        store.update(id) { $0.isStopped = true }
        driver(for: id)?.deactivate()
    }

    /// 没停着的几个。
    var active: [BotProfile] { store.profiles.filter { !$0.isStopped } }

    func stopAll() {
        for profile in active { stop(profile.id) }
    }

    /// 停下再接上，同一个会话。
    func restart(_ id: UUID) {
        stop(id)
        start(id)
    }

    /// 用户明说要重新开始：之前的会话不再接（记录还在 Claude Code / Codex 那边），聊天记录留着。
    func newSession(_ id: UUID) {
        guard let profile = store.profile(id), let driver = driver(for: id) else { return }
        store.update(id) {
            $0.sessionID = nil
            $0.carry = nil
            $0.isStopped = false
        }
        driver.reset()
        driver.hub.note(String(localized: "已开始新的会话，之前的内容它不再记得", comment: "Bot 聊天里的系统提示"))
        sayStartPrompt(profile)
    }

    private func sayStartPrompt(_ profile: BotProfile) {
        guard !profile.startPrompt.isEmpty else { return }
        try? hub(for: profile.id)?.send(text: profile.startPrompt, files: [])
    }

    /// 删掉 bot 和它的聊天记录。旧控制台的数据、会话自己的记录、项目里的文件都不动。
    func remove(_ id: UUID) {
        driver(for: id)?.reset()
        let hub = hubs[id]
        drivers[id] = nil
        hubs[id] = nil
        store.remove(id)
        hub?.removeFiles()
    }
}

extension AgentHistoryTool {
    /// 聊天里怎么称呼它。
    nonisolated var agentName: String { self == .claude ? ConsoleCopy.defaultAgent : displayName }
}
