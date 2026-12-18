import AppKit

/// 「在终端中打开」的路由：把主机作为**新标签**送进已有的终端窗口，而不是每台主机
/// 各开一个窗口。
///
/// 终端窗口不再绑定单台服务器——一个窗口的不同标签可以连不同主机。各窗口出现时在这里
/// 登记「开标签」的入口，成为 key 时刷新「最近活跃」；Welcome / SFTP 窗口要打开终端时
/// 命令行的 `terminal-open` 都走 `openTab`：有活着的终端窗口就把标签送进最近活跃的那一个并带到前台，没有才
/// 新开（`TerminalWindowID` 只能在 Scene 环境里开，开窗口由调用方传进来）。会话 id 预先定好，调用方按它等会话
/// 登记——窗口里可能已经有别的会话，不能按窗口等。
@MainActor
final class TerminalWindowRouter {
    static let shared = TerminalWindowRouter()

    /// 要开的一个标签：连哪台主机、会话 id。
    struct Request: Equatable {
        let serverID: UUID
        let paneID: UUID
    }

    private struct Entry {
        weak var window: NSWindow?
        let openTab: @MainActor (Request) -> Void
    }

    /// 已经请求打开、还没登记的窗口。这段时间里再来的标签等它，不另开窗口。
    private struct Opening {
        let windowID: UUID
        let deadline: ContinuousClock.Instant
        var queued: [Request] = []
    }

    private var entries: [UUID: Entry] = [:]
    /// 按最近成为 key 的先后排列，最后一个最新。
    private var activationOrder: [UUID] = []
    private var opening: Opening?
    /// 等窗口登记的上限。过了就当它没开出来，下一个标签另开窗口。
    private let openingTimeout: Duration

    init(openingTimeout: Duration = .seconds(5)) {
        self.openingTimeout = openingTimeout
    }

    /// 终端窗口出现时登记。重复登记同一 id 视为更新（窗口对象可能晚于视图出现才拿到）。
    func register(windowID: UUID, window: NSWindow?, openTab: @escaping @MainActor (Request) -> Void) {
        let previous = entries[windowID]?.window
        entries[windowID] = Entry(window: window ?? previous, openTab: openTab)
        // 新窗口记成最近活跃：它刚被打开，通常马上就会成为 key。
        if !activationOrder.contains(windowID) {
            activationOrder.append(windowID)
        }
        if let opening, opening.windowID == windowID {
            self.opening = nil
            opening.queued.forEach(openTab)
        }
    }

    func unregister(windowID: UUID) {
        entries[windowID] = nil
        activationOrder.removeAll { $0 == windowID }
    }

    /// 开着的终端窗口，最近活跃的在前（Code 窗口「移到终端窗口」时找落点）。
    var windowIDsByRecency: [UUID] { activationOrder.reversed().filter { entries[$0] != nil } }

    /// 窗口成为 key 时调用：它就是下一次「在终端中打开」的落点。
    func markActive(windowID: UUID) {
        guard entries[windowID] != nil else { return }
        activationOrder.removeAll { $0 == windowID }
        activationOrder.append(windowID)
    }

    /// 给 `serverID` 开一个标签：送进最近活跃的终端窗口并带到前台；没有终端窗口才 `openWindow`。返回会话 id。
    @discardableResult
    func openTab(serverID: UUID, openWindow: (TerminalWindowID) -> Void) -> UUID {
        let request = Request(serverID: serverID, paneID: UUID())
        if let id = activationOrder.last, let entry = entries[id] {
            entry.openTab(request)
            entry.window?.bringToFront()
        } else if let opening, ContinuousClock.now < opening.deadline {
            self.opening?.queued.append(request)
        } else {
            let windowID = UUID()
            opening = Opening(windowID: windowID, deadline: ContinuousClock.now + openingTimeout)
            openWindow(TerminalWindowID(id: windowID, serverID: serverID, firstPaneID: request.paneID))
        }
        return request.paneID
    }
}
