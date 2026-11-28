import AppKit
import SwiftUI

/// 「打开终端」（配对的 Mac）的落点：配对的 Mac 的终端是终端窗口里的一种标签，不再一台 Mac 一扇窗口。
///
/// 已经有窗口接管着这台 Mac：切到那个窗口里它的标签。否则送进最近活跃的终端窗口；一个终端窗口都没有才由调用方
/// 新开一个（`OpenWindowAction.openRemoteMac`，`TerminalWindowID` 只能在 Scene 环境里开）。
@MainActor
final class RemoteMacTabRouter {
    static let shared = RemoteMacTabRouter()

    private struct Entry {
        weak var window: NSWindow?
        let hosts: @MainActor (String) -> Bool
        let open: @MainActor (String) -> Void
    }

    private var entries: [UUID: Entry] = [:]
    /// 按最近成为 key 的先后排列，最后一个最新。
    private var activationOrder: [UUID] = []

    init() {}

    /// 终端窗口出现时登记。重复登记同一 id 视为更新。
    func register(windowID: UUID, window: NSWindow?, hosts: @escaping @MainActor (String) -> Bool,
                  open: @escaping @MainActor (String) -> Void) {
        entries[windowID] = Entry(window: window ?? entries[windowID]?.window, hosts: hosts, open: open)
        if !activationOrder.contains(windowID) { activationOrder.append(windowID) }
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

    /// 送进已经接管着它的窗口，否则最近活跃的那个，并带到前台。返回 false = 没有终端窗口。
    @discardableResult
    func open(macID: String) -> Bool {
        let target = activationOrder.reversed().first { entries[$0]?.hosts(macID) == true } ?? activationOrder.last
        guard let target, let entry = entries[target] else { return false }
        entry.open(macID)
        entry.window?.bringToFront()
        return true
    }
}

extension OpenWindowAction {
    /// 打开一台配对的 Mac 的终端（没配对的在占位标签里走配对）：送进终端窗口（`RemoteMacTabRouter`），没有就新开一个。
    @MainActor
    func openRemoteMac(_ macID: String) {
        guard !RemoteMacTabRouter.shared.open(macID: macID) else { return }
        self(value: TerminalWindowID(id: UUID(), macID: macID))
    }
}

/// 把终端窗口登记进 `RemoteMacTabRouter`：挂上窗口时登记，离开时注销。
struct RemoteMacTabRouterBinding: NSViewRepresentable {
    let windowID: UUID
    let hosts: @MainActor (String) -> Bool
    let open: @MainActor (String) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView(binding: self) }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.binding = self
        nsView.registerIfNeeded()
    }

    final class ProbeView: NSView {
        var binding: RemoteMacTabRouterBinding

        init(binding: RemoteMacTabRouterBinding) {
            self.binding = binding
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                RemoteMacTabRouter.shared.unregister(windowID: binding.windowID)
            } else {
                registerIfNeeded()
            }
        }

        func registerIfNeeded() {
            guard let window else { return }
            let binding = binding
            RemoteMacTabRouter.shared.register(windowID: binding.windowID, window: window,
                                               hosts: binding.hosts, open: binding.open)
        }
    }
}
