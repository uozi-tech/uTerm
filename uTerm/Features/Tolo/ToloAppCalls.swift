import AppKit

/// Tolo 的界面能请 uTerm 做的几件事（登录、存草稿另有自己的）。界面只说要做什么：命令在这里定，它给的字不会进终端。
@MainActor
enum ToloAppCall {
    /// 打开设置、欢迎窗口、本机终端（App 在 Scene 环境里装）。
    static var openSettings: (() -> Void)?
    static var openWelcome: (() -> Void)?
    static var openShell: (() -> UUID?)?
    /// 在访达里选中。自检时换掉，不弹到用户屏幕上；下面这条也是，换成假的程序。
    static var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    static var prepare: (String) -> String = { $0 }

    /// 做成了为 true；不认得的、做不了的为 false。
    static func perform(_ name: String, _ data: Data) -> Bool {
        let values = (try? JSONSerialization.jsonObject(with: data) as? [String: String]) ?? [:]
        switch name {
        case "openHosts": return showHosts()
        case "openServers":
            ToloServerWindowID.open?(.init(server: nil))
            return true
        case "openServer":
            guard let server = server(values["id"]) else { return false }
            ToloServerWindowID.open?(.init(server: server.id))
            return true
        case "signOutServer":
            guard let server = server(values["id"]) else { return false }
            Task { await ToloServers.shared.signOut(server.id) }
            return true
        case "openLog": return showLog(values["name"] ?? "")
        case "openTerminal":
            guard let command = command(for: values["action"] ?? "") else { return false }
            return run(command)
        default: return false
        }
    }

    private static func server(_ id: String?) -> ToloServers.Server? { ToloServers.shared.all.first { $0.id.uuidString == id } }

    /// 主机上的入口在主机详情里（`ToloHostEntry`），开了才有；没开先去打开它的那一页。
    private static func showHosts() -> Bool {
        guard ToloSSHHosts.isOffered else { return false }
        if ToloSSHHosts.shared.isOn {
            openWelcome?()
        } else {
            UserDefaults.standard.set(SettingsSection.terminal.rawValue, forKey: SettingsTabSelection.key)
            openSettings?()
        }
        return true
    }

    private static func showLog(_ name: String) -> Bool {
        guard ["connector", "server"].contains(name) else { return false }
        let log = ToloHost.log.deletingLastPathComponent().appending(path: "logs/tolo-\(name == "connector" ? "connect" : "server").log")
        reveal(log)
        return true
    }

    /// 只有这几条。登录要人在终端里完成，uTerm 不碰密码。
    nonisolated static func command(for action: String) -> String? {
        [
            "signIn:claude": "claude /login",
            "signIn:codex": "codex login",
            "signIn:antigravity": "agy login",
        ][action]
    }

    /// 在新开的本机终端里打进去，用户看得到打的是什么。
    private static func run(_ command: String) -> Bool {
        guard let id = openShell?() else { return false }
        Task {
            // 新开的窗口要一会儿才有这个标签。
            for _ in 0..<100 {
                if let pane = LocalShellWindowRouter.shared.model(containing: id)?.pane(id) {
                    pane.session.startTrackedRun(prepare(command), inSubshell: false)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return true
    }
}
