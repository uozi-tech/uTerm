import SwiftData
import SwiftUI

/// 重新打开 App 后要恢复的终端标签。
///
/// 只记直连主机、还没断开的终端标签：主机的 id 加主机上那个会话的 id（远控标签跟着 Mac 走，文件标签重新打开就是了）。
/// App 被系统结束、被用户划掉都不走关标签的流程，主机上的会话还在跑；重新打开时凭这张表把标签开回来，
/// `PersistentSSHConnection` 用原来的会话 id 接回同一个 shell，画面从存在主机上的检查点还原。
/// 关标签会从表里拿掉（主机上的会话也随之结束）。只存在本机，不同步。偏好键的值永远不改。
///
/// Code 页上直连主机的 Code 也记（`codeTabs`，键名是 Code 还是工作区里一种标签页时起的，格式只加不改）：重新打开后照原样
/// 放回 Code 页，里面跑着的会话接回它里面。为了旧版读到新表时不丢会话，Code 里的会话仍旧按终端标签页记在 `tabs` 里（排在
/// 工作区的终端标签后面），只是多一个 `codeTab` 标明它属于哪台主机的 Code：最早的旧版不认这两个键，照旧把它们开成普通终端
/// 标签页；Code 还是标签页时的旧版按 `codeTabs` 把它们放回 Code；新版放回 Code 页。里面没有会话在跑的 Code
/// 最早的旧版读不到（它本来也不恢复）。那时写的表（Code 是工作区里的标签页）新版照样读：Code 放进 Code 页。
nonisolated struct MobileTerminalTabArchive: Codable, Equatable {
    struct Tab: Codable, Equatable {
        var hostID: UUID
        var sessionID: UUID
        /// 这个会话跑在哪台主机的 Code 里（`CodeTab.record.id`）；普通终端标签页为 nil。
        var codeTab: UUID? = nil
    }

    /// Code 页上的一台主机：记下来的样子（哪台主机、里面的会话、看着哪一个）。
    struct CodeTab: Codable, Equatable {
        /// Code 还是工作区里的标签页时，它排在 `tabs` 的第几个之前。Code 不在工作区里了：新版写 0，读的时候只用它排先后
        /// （旧表里的几台主机按原来标签页的先后放进 Code 页）。
        var position: Int
        var record: CodeTabRecord
    }

    var tabs: [Tab] = []
    /// 工作区前台的那个终端标签在 `tabs` 里的下标。Code 还是标签页时写的旧表里，前台是 Code 时它指向那个 Code
    /// 此刻看着的会话（没有就是它的第一个）；新版读到这种的，把那台主机选成 Code 页的当前主机。
    var activeIndex: Int?
    /// 当时工作区是展开的（正看着终端）。
    var showsWorkspace = false
    /// Code 页上直连主机的 Code。最早的旧版写的没有。
    var codeTabs: [CodeTab]? = nil
    /// Code 页的当前主机（`CodeTab.record.id`）。Code 还是标签页时写的旧表里是前台的那个 Code。
    var activeCodeTab: UUID? = nil

    /// 有没有要恢复的东西。
    var isEmpty: Bool { tabs.isEmpty && (codeTabs ?? []).isEmpty }

    init() {}

    /// Code 那一段是别的版本写的、解不开时当没有：终端标签照样开回来（那些会话退回普通终端标签页）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try container.decode([Tab].self, forKey: .tabs)
        activeIndex = try container.decodeIfPresent(Int.self, forKey: .activeIndex)
        showsWorkspace = try container.decode(Bool.self, forKey: .showsWorkspace)
        codeTabs = try? container.decodeIfPresent([CodeTab].self, forKey: .codeTabs)
        activeCodeTab = try? container.decodeIfPresent(UUID.self, forKey: .activeCodeTab)
    }

    static func load(from defaults: UserDefaults) -> MobileTerminalTabArchive {
        guard let data = defaults.data(forKey: DefaultsKey.mobileRestorableTerminalTabs),
              let archive = try? JSONDecoder().decode(MobileTerminalTabArchive.self, from: data) else {
            return MobileTerminalTabArchive()
        }
        return archive
    }

    func save(to defaults: UserDefaults) {
        guard !isEmpty, let data = try? JSONEncoder().encode(self) else {
            defaults.removeObject(forKey: DefaultsKey.mobileRestorableTerminalTabs)
            return
        }
        defaults.set(data, forKey: DefaultsKey.mobileRestorableTerminalTabs)
    }
}

extension MobileWorkspace {
    /// 此刻值得恢复的终端标签（按标签条上的先后，第一格在前）与 Code 页上的主机（按 Code 页上的先后，里面的会话记在
    /// 终端标签后面）。
    func terminalTabArchive(showsWorkspace: Bool) -> MobileTerminalTabArchive {
        var archive = MobileTerminalTabArchive()
        var codeTabs: [MobileTerminalTabArchive.CodeTab] = []
        let activeID = activeTab?.id
        func restorable(_ term: TermTab) -> Bool {
            term.remote == nil && term.controller.state != .disconnected && !term.host.isDeleted
                && term.host.modelContext != nil
        }
        for pane in panes {
            for case .terminal(let term) in tabs(in: pane) {
                guard restorable(term) else { continue }
                if term.id == activeID { archive.activeIndex = archive.tabs.count }
                archive.tabs.append(.init(hostID: term.host.id, sessionID: term.controller.hostSessionID))
            }
        }
        let activeCode = activeCode
        for code in codes {
            let included = code.runs.runs.filter { restorable($0.terminal) }
            let record = code.archiveRecord(including: included)
            if let record {
                codeTabs.append(.init(position: 0, record: record))
                if code === activeCode { archive.activeCodeTab = code.id }
            }
            for run in included {
                archive.tabs.append(.init(hostID: run.terminal.host.id, sessionID: run.terminal.controller.hostSessionID,
                                          codeTab: record?.id))
            }
        }
        archive.codeTabs = codeTabs.isEmpty ? nil : codeTabs
        archive.showsWorkspace = showsWorkspace && !archive.isEmpty
        return archive
    }
}

extension MobileTerminalTabArchive {
    /// 把表里的终端标签开回工作区、Code 放回 Code 页，交给 `start` 建连。主机已经不在（被删了、改成仅 SFTP）的跳过。
    /// 返回开回来的终端（含 Code 里接回的）。
    ///
    /// `makeCodeTab` 给出一台主机的 Code（开在记下来的目录）；给了就按 `codeTabs` 把 Code 放回 Code 页（不切页面），
    /// 记在它名下的会话接回它里面（`ClaudeHistoryTab.restoreRuns`）。没给（或那个 Code 开不出来：主机没了、
    /// 这台主机已经有一个了）时那些会话照普通终端标签页开，同旧版。
    @MainActor
    @discardableResult
    func restore(into workspace: MobileWorkspace, hosts: [ServerProfile],
                 transportFactory: MobileTerminalTransportFactory = .live,
                 makeCodeTab: ((ServerProfile, CodeTabRecord) -> ClaudeHistoryTab)? = nil,
                 start: (TermTab) -> Void) -> [TermTab] {
        func host(_ id: UUID?) -> ServerProfile? {
            id.flatMap { id in hosts.first { $0.id == id && !$0.sftpOnly } }
        }
        var opened: [TermTab] = []
        // 开出来的 Code，键是 `CodeTabRecord.id`。
        var codesOpened: [UUID: ClaudeHistoryTab] = [:]
        var sessionsInCodes: Set<UUID> = []
        var activeCode: ClaudeHistoryTab?
        // 旧表里的按原来标签页的先后（同一位置的照写下的先后）。
        let pendingCodes = (makeCodeTab == nil ? [] : codeTabs ?? []).enumerated()
            .sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }.map(\.element)

        for entry in pendingCodes {
            guard let makeCodeTab, codesOpened[entry.record.id] == nil, let server = host(entry.record.host),
                  workspace.existingHistory(host: server.persistentModelID) == nil else { continue }
            let code = workspace.openHistory(makeCodeTab(server, entry.record), activate: false)
            var terminals: [UUID: TermTab] = [:]
            for run in entry.record.runs where tabs.contains(where: {
                $0.sessionID == run.session && $0.codeTab == entry.record.id
            }) {
                terminals[run.session] = TermTab(host: server, transportFactory: transportFactory,
                                                 hostSessionID: run.session)
            }
            let adopted = code.restoreRuns(entry.record, terminals: terminals, start: start)
            sessionsInCodes.formUnion(adopted)
            opened += adopted.compactMap { terminals[$0] }
            codesOpened[entry.record.id] = code
            if entry.record.id == activeCodeTab { activeCode = code }
        }

        var activeTabID: UUID?
        for (index, entry) in tabs.enumerated() {
            if entry.codeTab != nil, sessionsInCodes.contains(entry.sessionID) {
                // 旧表：前台是 Code（`activeIndex` 指着它的会话）：那台主机做 Code 页的当前主机，看哪个由它自己还原。
                if index == activeIndex, activeCode == nil,
                   let code = codesOpened.values.first(where: { $0.runs.runs.contains {
                       $0.terminal.controller.hostSessionID == entry.sessionID } }) {
                    activeCode = code
                }
                continue
            }
            guard let host = host(entry.hostID) else { continue }
            let term = TermTab(host: host, transportFactory: transportFactory, hostSessionID: entry.sessionID)
            workspace.open(.terminal(term), activate: false)
            start(term)
            opened.append(term)
            if index == activeIndex, activeTabID == nil { activeTabID = term.id }
        }
        if let activeTabID { workspace.activate(activeTabID) }
        if let activeCode { workspace.activateCode(activeCode.id) }
        return opened
    }
}

/// 挂在根视图里的一个看不见的视图：启动时把上次的终端标签开回来，之后标签有变化就记下来。
struct MobileTerminalTabRestorer: View {
    @Environment(MobileStore.self) private var store
    @Environment(MobileWorkspace.self) private var workspace
    @Environment(HostKeyChallengeRelay.self) private var relay
    @Environment(\.modelContext) private var context
    @Environment(SubscriptionStore.self) private var subscriptions: SubscriptionStore?
    /// 订阅主机表（和 `WorkspaceScreen` 同一种取法）：首次出现时结果已经在了。
    @Query private var hosts: [ServerProfile]
    /// 测试宿主和正式版共用一份偏好：在里面记、恢复标签会把测试开的假标签变成对真实主机的连接，所以不碰。
    var defaults: UserDefaults? = TestHostEnvironment.isActive ? nil : .standard
    @State private var didRestore = false
    /// 恢复之前用户已经碰过屏幕（见 `revealsWorkspace`）。
    @State private var touchedBeforeRestore = false

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                if !didRestore { FirstTouchObserver { touchedBeforeRestore = true } }
            }
            // 先等订阅状态读出来：没订阅就不把上次的会话连回去（连接也在订阅里）。
            .task {
                await subscriptions?.waitUntilResolved()
                restoreOnce()
            }
            .onChange(of: workspace.terminalTabArchive(showsWorkspace: store.showWorkspace)) { _, archive in
                guard didRestore, let defaults else { return }
                archive.save(to: defaults)
            }
    }

    private func restoreOnce() {
        defer { workspace.awaitsRestore = false }
        guard !didRestore, let defaults else { return }
        guard subscriptions?.isEntitled ?? true else { return }
        didRestore = true
        let archive = MobileTerminalTabArchive.load(from: defaults)
        guard !archive.isEmpty else { return }
        let container = context.container
        archive.restore(into: workspace, hosts: hosts, makeCodeTab: { host, record in
            ClaudeHistoryTab(server: host, directory: record.directory, container: container)
        }) { term in
            term.controller.start(profile: term.host, container: container, relay: relay)
        }
        if Self.revealsWorkspace(archive: archive, hasTabs: !workspace.tabs.isEmpty,
                                 touchedBeforeRestore: touchedBeforeRestore) {
            store.showWorkspace = true
        }
    }

    /// 恢复完要不要把工作区滑出来：上次退出时开着、确实开回了标签，而且用户还没动过。
    ///
    /// 恢复要先等订阅状态，刚装完 App 时要好几秒，这期间用户在主机页上点开的东西（Mac 面板、主机详情）会被滑进来的
    /// 工作区垫在底下，像是界面自己跳了（2026-12-09 Duo）。碰过屏幕就只把标签开回来，主机页工具栏的「标签页 N」回得去。
    static func revealsWorkspace(archive: MobileTerminalTabArchive, hasTabs: Bool, touchedBeforeRestore: Bool) -> Bool {
        archive.showsWorkspace && hasTabs && !touchedBeforeRestore
    }
}
