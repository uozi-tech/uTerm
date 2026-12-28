import AppKit
import Foundation
import UPaneGroups

/// Code 窗口的路由：每台主机至多一扇（本机、一台 SSH 主机、一台配对的 Mac 各算一台）。要开某台主机的 Code 时先看它的窗口
/// 开着没有：开着就带到前台、直接在里面做；没开就开一扇（`CodeWindowID` 只能在 Scene 环境里开，开窗口的入口由 App 装进来），
/// 窗口准备好之后再做（`ready`）。
///
/// Code 窗口自己的模型是一个 `.code` 角色的 `TerminalWindowModel`（见 `TerminalWindowModel+Code`）；它也在这里登记，
/// 好让通知、终端窗口的入口按主机找到它。
@MainActor
final class CodeWindowRouter {
    static let shared = CodeWindowRouter()

    /// 窗口准备好之后要在它的模型上做的事。
    typealias Step = @MainActor (TerminalWindowModel) -> Void

    /// 开一扇 Code 窗口（App 在 Scene 环境里装）。
    var openWindow: (@MainActor (_ id: CodeWindowID) -> Void)?
    /// 开一扇终端窗口（配对的 Mac 的终端还没有窗口接着时）。
    var openTerminalWindow: (@MainActor (TerminalWindowID) -> Void)?

    private struct Entry {
        let host: CodeWindowHost
        weak var window: NSWindow?
        weak var model: TerminalWindowModel?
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

    /// Code 窗口准备好（Code 窗格开好）时登记。重复登记同一 id 只更新。返回等着它的那些事。
    @discardableResult
    func register(windowID: UUID, host: CodeWindowHost, window: NSWindow?, model: TerminalWindowModel) -> [Step] {
        let previous = entries[windowID]?.window
        entries[windowID] = Entry(host: host, window: window ?? previous, model: model)
        if !activationOrder.contains(windowID) { activationOrder.append(windowID) }
        guard let pending = opening[host] else { return [] }
        opening[host] = nil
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

    // MARK: 打开

    /// 打开 `host` 的 Code 窗口并带到前台，准备好之后做 `step`（已经开着就马上做）。`directory`：新开的窗口
    /// 「新会话」默认开在哪（已经开着的由 `step` 自己定位）。
    func open(_ host: CodeWindowHost, directory: String? = nil, then step: Step? = nil) {
        if let existing = entry(for: host)?.entry, let model = existing.model {
            existing.window?.bringToFront()
            step?(model)
            return
        }
        if var pending = opening[host], ContinuousClock.now < pending.deadline {
            if let step { pending.steps.append(step) }
            opening[host] = pending
            return
        }
        let id = UUID()
        opening[host] = Opening(windowID: id, deadline: .now + openingTimeout, steps: step.map { [$0] } ?? [])
        openWindow?(CodeWindowID(host: host, id: id, directory: directory))
    }

    /// 打开某台主机的 Code（终端窗口、欢迎窗口、菜单、命令面板的入口）：带到前台；`directory` 记成「新会话」的目录、
    /// 列表定位过去。`hostName`：SSH 主机的名字（新开时用）。
    func showCode(_ host: CodeWindowHost, directory: String? = nil, hostName: String? = nil) {
        // 这台 Mac 的 Code 换成了 Tolo；bot 还在原来的窗口里（`showBot`）。
        if host == .local, ToloHost.isBundled { return ToloHost.shared.show(directory: directory) }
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

    /// 窗口准备不起来（主机删了、窗口一出来就关了）：放掉等着它的事，下一次再开时重新开。
    func abandon(host: CodeWindowHost, windowID: UUID) {
        if opening[host]?.windowID == windowID { opening[host] = nil }
    }

    // MARK: 配对的 Mac

    /// 打开（或切到）终端窗口里这台 Mac 的标签，把它上面的这个终端放到前台。
    func revealRemoteSession(macID: String, session: UUID) {
        openRemoteMacTerminals(macID)
        TerminalTabHub.shared.models.first { $0.remote(macID) != nil }?.remote(macID)?.bringToFront(session)
    }

    private func openRemoteMacTerminals(_ macID: String) {
        guard !RemoteMacTabRouter.shared.open(macID: macID) else { return }
        openTerminalWindow?(TerminalWindowID(id: UUID(), macID: macID))
    }
}
