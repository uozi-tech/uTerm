import AppKit
import SwiftUI
import UPaneTree
@testable import uTerm

/// 终端窗口（标签条在标题栏里，SSH 与本机标签混排，标签里套分屏）。
extension UICatalog {
    static var terminalWindow: [UICatalogEntry] {
        let source = "uTerm/Features/Terminal/Window/TerminalWindowTitleBar.swift"
        return [
            // 两台主机 + 两个本机 shell 混在一条标签条上；当前是分了屏的 SSH 标签。
            UICatalogEntry("终端窗口/混排主机与本机", source: source, symbol: "TerminalWindowTitleBar", live: true) { stage in
                try await mixedRender(stage, active: .ssh)
            },
            // 同一个窗口，当前切到本机 shell：标题栏右端没有端口转发和 Agent，底下没有状态栏。
            UICatalogEntry("终端窗口/混排_本机标签在前台", source: source, symbol: "TerminalWindowTitleBar",
                           live: true) { stage in
                try await mixedRender(stage, active: .local)
            },
            // 标签很多、窗口又窄：标签条横向滚动，当前标签滚进可见区，「＋」紧跟在后面。
            UICatalogEntry("终端窗口/标签很多_窄窗口", source: source, symbol: "TerminalWindowTitleBar",
                           size: CGSize(width: 760, height: 480), live: true) { stage in
                try await manyTabsRender(stage)
            },
        ]
    }

    private static func mixedRender(_ stage: UICatalogStage, active: TerminalWindowModel.Kind) async throws
        -> UICatalogRender {
        let s = try stage.session()
        let web = s.host("prod-web-01"), db = s.host("prod-db")
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        window.ssh.openServer(profileID: web.id, title: web.name)
        window.ssh.splitActivePane(direction: .horizontal)
        let sshTab = window.strip.activeID
        window.local.addTab(directory: "/Users/demo/Workspace/shop-api")
        window.ssh.openServer(profileID: db.id, title: db.name)
        let localTab = window.local.tabs.tabID(ofPane: window.local.addTab())
        window.strip.activeID = active == .ssh ? sshTab : localTab
        let render = try await windowRender(s, window, server: web) { pane in
            pane === window.ssh.terminalTabs.panes.first?.payload ? UICatalogTerminalScripts.nginx
                : UICatalogTerminalScripts.memory
        }
        return render
    }

    private static func manyTabsRender(_ stage: UICatalogStage) async throws -> UICatalogRender {
        let s = try stage.session()
        let hosts = ["prod-web-01", "prod-web-02", "prod-db", "staging"].map(s.host)
        let window = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        for (index, host) in hosts.enumerated() {
            window.ssh.openServer(profileID: host.id, title: host.name)
            window.local.addTab()
            if index == 1 { window.ssh.openServer(profileID: host.id, title: host.name) }
        }
        window.strip.activate(at: 6)
        return try await windowRender(s, window, server: hosts[0]) { _ in UICatalogTerminalScripts.memory }
    }

    /// 每个终端（SSH 与本机）接一个已连上的假后端，尺寸停稳后喂写好的输出。
    private static func windowRender(_ s: UICatalogStage.Session, _ window: TerminalWindowModel, server: ServerProfile,
                                     script: @escaping @MainActor (AnyObject) -> String) async throws -> UICatalogRender {
        let sshPanes = window.ssh.terminalTabs.panes.map(\.payload).filter(\.isTerminal)
        let localPanes = window.local.panes
        let sessions: [(AnyObject, TerminalSession)] = sshPanes.map { ($0, $0.session) } + localPanes.map { ($0, $0.session) }
        for (_, session) in sessions {
            session.attentionSink = { _ in }
            await session.connect(using: MockBackend())
        }
        let view = s.wrap(TerminalWindowView(windowID: TerminalWindowID(id: UUID(), serverID: server.id),
                                             catalogWindow: window))
        return UICatalogRender(view, after: { _ in
            try? await Task.sleep(for: .milliseconds(400))
            for (owner, session) in sessions { session.feedOutput(text: script(owner)) }
            try? await Task.sleep(for: .milliseconds(300))
        }, cleanup: {
            window.dispose(registry: nil, windowID: nil)
        })
    }
}
