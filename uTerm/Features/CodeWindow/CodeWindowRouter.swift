import AppKit
import Foundation
import UPaneGroups

/// Code 窗口的路由：每台主机至多一扇（本机、一台 SSH 主机、一台配对的 Mac 各算一台）。要开某台主机的 Code 时先看它的窗口
/// 开着没有：开着就带到前台、直接在里面做；没开就开一扇（`CodeWindowID` 只能在 Scene 环境里开，开窗口的入口由 App 装进来），
/// 窗口准备好之后再做（`ready`）。
///
/// Code 窗口自己的模型是一个 `.code` 角色的 `TerminalWindowModel`（见 `TerminalWindowModel+Code`）；它也在这里登记，
/// 好让远控 64 号消息、控制台通知、终端窗口的入口按主机找到它。
@MainActor
final class CodeWindowRouter {
    static let shared = CodeWindowRouter()

    /// 窗口准备好之后要在它的模型上做的事。
    typealias Step = @MainActor (TerminalWindowModel) -> Void

    /// 开一扇 Code 窗口（App 在 Scene 环境里装）。`forRemote`：替远端设备开的（应用锁着也挂内容，见 `AppLockRemoteAccess`）。
    var openWindow: (@MainActor (_ id: CodeWindowID, _ forRemote: Bool) -> Void)?
    /// 开一扇终端窗口（「移到终端窗口」时一个终端窗口都没有）。
    var openTerminalWindow: (@MainActor (TerminalWindowID) -> Void)?
    /// 开着的终端窗口，最近用过的在前（「移到终端窗口」的落点）。测试换成假的。
    var terminalWindows: @MainActor () -> [TerminalWindowModel] = {
        TerminalWindowRouter.shared.windowIDsByRecency.compactMap { TerminalTabHub.shared.model(forWindow: $0) }
    }

    private struct Entry {
        let host: CodeWindowHost
        weak var window: NSWindow?
        weak var model: TerminalWindowModel?
        /// 把恢复器为另一个窗口 id 留下的会话接进这扇窗口（同一台主机重启前有过几处 Code，见 `HeldCodeWindowSplit`）。
        let adoptPending: @MainActor (UUID) -> Void
    }

    /// 已经请求打开、还没准备好的窗口。这段时间里再来的请求等它，不另开。
    private struct Opening {
        let windowID: UUID
        let deadline: ContinuousClock.Instant
        var steps: [Step] = []
    }

    private var entries: [UUID: Entry] = [:]
    private var opening: [CodeWindowHost: Opening] = [:]
    /// 按最近成为 key 的先后排列，最后一个最新。
    private var activationOrder: [UUID] = []
    private let openingTimeout: Duration

    init(openingTimeout: Duration = .seconds(5)) {
        self.openingTimeout = openingTimeout
    }

    // MARK: 登记

    /// Code 窗口准备好（第一批会话接回、Code 窗格开好）时登记。重复登记同一 id 只更新。返回等着它的那些事。
    @discardableResult
    func register(windowID: UUID, host: CodeWindowHost, window: NSWindow?, model: TerminalWindowModel,
                  adoptPending: @escaping @MainActor (UUID) -> Void) -> [Step] {
        let previous = entries[windowID]?.window
        entries[windowID] = Entry(host: host, window: window ?? previous, model: model, adoptPending: adoptPending)
        if !activationOrder.contains(windowID) { activationOrder.append(windowID) }
        guard let pending = opening[host] else { return [] }
        opening[host] = nil
        // 开的不是这一扇（同一台主机抢先开出来了另一扇）：等着的会话 id 也接进来。
        if pending.windowID != windowID { adoptPending(pending.windowID) }
        return pending.steps
    }

    /// 窗口对象晚于模型拿到时补上。
    func update(windowID: UUID, window: NSWindow?) {
        guard let window, var entry = entries[windowID] else { return }
        entry.window = window
        entries[windowID] = entry
    }

    func unregister(windowID: UUID) {
        entries[windowID] = nil
        activationOrder.removeAll { $0 == windowID }
    }

    func markActive(windowID: UUID) {
        guard entries[windowID] != nil else { return }
        activationOrder.removeAll { $0 == windowID }
        activationOrder.append(windowID)
    }

    // MARK: 查询

    private func entry(for host: CodeWindowHost) -> (id: UUID, entry: Entry)? {
        for id in activationOrder.reversed() {
            if let entry = entries[id], entry.host == host, entry.model != nil { return (id, entry) }
        }
        return nil
    }

    func model(for host: CodeWindowHost) -> TerminalWindowModel? { entry(for: host)?.entry.model }

    func window(for host: CodeWindowHost) -> NSWindow? { entry(for: host)?.entry.window }

    /// 开着的 Code 窗口，最近活跃的在前。
    var models: [TerminalWindowModel] { activationOrder.reversed().compactMap { entries[$0]?.model } }

    /// 跑着这个会话的 Code 窗口。
    func model(holdingSession id: UUID) -> TerminalWindowModel? {
        models.first { $0.codeTabHolding(id) != nil }
    }

    // MARK: 打开

    /// 打开 `host` 的 Code 窗口并带到前台，准备好之后做 `step`（已经开着就马上做）。`windowID`：用这个 id 开（接回上次的
    /// 会话）；这台主机的窗口已经开着、id 不同时，把恢复器为那个 id 留下的会话接进开着的这一扇。`directory`：新开的窗口
    /// 「新会话」默认开在哪（已经开着的由 `step` 自己定位）。
    func open(_ host: CodeWindowHost, windowID: UUID? = nil, directory: String? = nil, forRemote: Bool = false,
              then step: Step? = nil) {
        if let (id, existing) = entry(for: host), let model = existing.model {
            if let windowID, windowID != id { existing.adoptPending(windowID) }
            if !forRemote { existing.window?.bringToFront() }
            step?(model)
            return
        }
        if var pending = opening[host], ContinuousClock.now < pending.deadline {
            if let step { pending.steps.append(step) }
            if let windowID, windowID != pending.windowID {
                // 等它准备好再把这个 id 的会话接进去。
                pending.steps.append { [weak self] _ in self?.entries[pending.windowID]?.adoptPending(windowID) }
            }
            opening[host] = pending
            return
        }
        let id = windowID ?? UUID()
        opening[host] = Opening(windowID: id, deadline: .now + openingTimeout, steps: step.map { [$0] } ?? [])
        openWindow?(CodeWindowID(host: host, id: id, directory: directory), forRemote)
    }

    /// 打开某台主机的 Code（终端窗口、欢迎窗口、菜单、命令面板的入口）：带到前台；`directory` 记成「新会话」的目录、
    /// 列表定位过去。`hostName`：SSH 主机的名字（新开时用）。
    func showCode(_ host: CodeWindowHost, directory: String? = nil, hostName: String? = nil) {
        open(host, directory: directory) { $0.openCode(directory: directory, hostName: hostName) }
    }

    /// 「打开控制台」（⌥⌘K）、点了控制台的通知：打开这台 Mac 的 Code，选中 `botID`（缺省第一个控制台）。
    func showBot(_ botID: UUID? = nil) {
        let target = botID ?? BotStore.shared.profiles.first?.id
        open(.local) { $0.showBot(target) }
    }

    /// 点了会话的通知：打开它那台主机的 Code，切到它。
    func showChat(_ remoteID: String, on host: CodeWindowHost) {
        open(host) { model in
            guard let code = model.openCode(directory: nil) else { return }
            Task { await code.showChat(remoteID: remoteID) }
        }
    }

    /// 打开 `host` 的 Code 窗口，等它准备好（远控 64 号消息要在里面做事）。超时、开不出来为 nil。
    func openAndWait(_ host: CodeWindowHost, directory: String?, forRemote: Bool,
                     timeout: Duration = .seconds(10)) async -> TerminalWindowModel? {
        if let model = model(for: host) { return model }
        let box = CodeWindowWaiter()
        open(host, directory: directory, forRemote: forRemote) { model in box.finish(model) }
        let timer = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            box.finish(nil)
        }
        let model = await box.value()
        timer.cancel()
        return model
    }

    /// 窗口准备不起来（主机删了、窗口一出来就关了）：放掉等着它的事，下一次再开时重新开。
    func abandon(host: CodeWindowHost, windowID: UUID) {
        if opening[host]?.windowID == windowID { opening[host] = nil }
    }

    // MARK: 移到终端窗口

    /// 把 Code 窗口里的一个普通终端标签（「移到终端窗口」从 Code 里拿出来的那个会话）交给最近用过的终端窗口，切到它、带到
    /// 前台；一个终端窗口都没有就新开一扇，开出来时接过去（同把标签拖出成新窗口，`TerminalTabHub`）。会话不断，它开着的文件
    /// 一起过去。返回交没交出去（新开窗口的算交出去了）。
    @discardableResult
    func sendToTerminalWindow(_ tabID: UUID, from source: TerminalWindowModel) -> Bool {
        let codeTab = source.codeTabID
        defer { if let codeTab, source.strip.order.contains(codeTab) { source.strip.activeID = codeTab } }
        for target in terminalWindows() {
            guard target !== source, target.role == .terminal else { continue }
            guard source.moveTab(tabID, to: target, at: .end) else { return false }
            target.strip.activeID = tabID
            target.hostWindow?.bringToFront()
            return true
        }
        guard let openTerminalWindow,
              let windowID = TerminalTabHub.shared.prepareTearOff(tabID, from: source) else { return false }
        openTerminalWindow(TerminalWindowID(id: windowID))
        return true
    }

    // MARK: 配对的 Mac

    /// 那台 Mac 把 Code 里的一个会话挪成了它那边的终端标签之后：打开（或切到）终端窗口里这台 Mac 的标签，把那个会话放到前台。
    func revealRemoteSession(macID: String, session: UUID) {
        openRemoteMacTerminals(macID)
        TerminalTabHub.shared.models.first { $0.remote(macID) != nil }?.remote(macID)?.bringToFront(session)
    }

    /// 老 Mac（不能请它在 Code 里做事）上「继续这个会话」：在那台 Mac 上新开本机终端跑（同历史会话窗口）。
    func runInRemoteTerminal(macID: String, directory: String, command: String) async throws {
        if let handler = ClaudeHistoryResumeRouter.shared.remoteHandler(for: macID) {
            try await handler(directory, command)
            return
        }
        ClaudeHistoryResumeRouter.shared.queueRemote(macID, directory: directory, command: command)
        openRemoteMacTerminals(macID)
    }

    private func openRemoteMacTerminals(_ macID: String) {
        guard !RemoteMacTabRouter.shared.open(macID: macID) else { return }
        openTerminalWindow?(TerminalWindowID(id: UUID(), macID: macID))
    }
}

/// `openAndWait` 等窗口准备好：先到的那一个算数（准备好了，或超时）。
@MainActor
private final class CodeWindowWaiter {
    private var result: TerminalWindowModel??
    private var continuation: CheckedContinuation<TerminalWindowModel?, Never>?

    func finish(_ model: TerminalWindowModel?) {
        guard result == nil else { return }
        result = .some(model)
        continuation?.resume(returning: model)
        continuation = nil
    }

    func value() async -> TerminalWindowModel? {
        if let result { return result }
        return await withCheckedContinuation { continuation = $0 }
    }
}
