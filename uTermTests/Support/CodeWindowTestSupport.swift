import Foundation
@testable import uTerm

/// 远控 64 号消息找 Code 窗口的假落点（`CodeWindowLookup`）：开着的按主机放在 `windows`，没开的由 `make` 开一扇（nil =
/// 开不出来），每次开都记在 `opened`。
@MainActor
final class CodeWindowFakeLookup {
    var windows: [CodeWindowHost: TerminalWindowModel] = [:]
    private(set) var opened: [(host: CodeWindowHost, directory: String?)] = []
    var make: ((CodeWindowHost, String?) -> TerminalWindowModel?)?

    init(_ windows: [CodeWindowHost: TerminalWindowModel] = [:]) {
        self.windows = windows
    }

    var lookup: CodeWindowLookup {
        CodeWindowLookup(existing: { [unowned self] host in self.windows[host] },
                         open: { [unowned self] host, directory in
                             self.opened.append((host, directory))
                             guard let window = self.make?(host, directory) else { return nil }
                             self.windows[host] = window
                             return window
                         })
    }
}

/// 本机的 Code 窗口模型（`.code(.local)` 角色的 `TerminalWindowModel`），同 `CodeWindowView` 那样接进注册表。shell 接
/// `startShell`（测试给假后端）。「移到终端窗口」交出去的标签记在 `sentToTerminalWindow`，留在原处（测试里没有终端窗口）。
@MainActor
final class LocalCodeWindowRig {
    let window: TerminalWindowModel
    let windowID = UUID()
    private(set) var sentToTerminalWindow: [UUID] = []
    private weak var registry: TerminalSessionRegistry?

    var model: LocalShellWindowModel { window.local }

    init(registry: TerminalSessionRegistry?, startShell: @escaping @MainActor (LocalShellPane) -> Void = { _ in }) {
        window = TerminalWindowModel(local: LocalShellWindowModel(startShell: startShell), role: .code(.local))
        self.registry = registry
        window.sendTabToTerminalWindow = { [weak self] tab in self?.sentToTerminalWindow.append(tab) }
        if let registry { window.attach(registry: registry, windowID: windowID) }
    }

    func dispose() { window.dispose(registry: registry, windowID: windowID) }
}
