import AppKit

/// 有设备在看 / 控制这台 Mac 的屏幕、或有程序在操作它（computer use）时，菜单栏里常驻一个图标。
/// 点开是「×× 正在控制这台 Mac · 断开」与「××上的 claude 正在操作这台 Mac · 停止」（每个程序会话一组）。
///
/// 以前是屏幕顶部正中的一条浮动胶囊，压在窗口标题栏、浏览器标签栏上；雷电直连两台 Mac 拼屏协同时它整天挂着，更碍事。
/// 改成和系统「屏幕共享」被控时一样的菜单栏图标：不挡内容，断开仍然两下点击；采集屏幕时系统自己还会亮录屏指示。
/// 远控进程（`LSUIElement`、`.accessory`）与 App 内回退都能挂菜单栏图标，不依赖窗口。
@MainActor
final class RemoteDesktopIndicator {
    private let server: RemoteHostServer
    /// 菜单栏图标：没人在看、没程序在操作时为 nil（图标从菜单栏拿掉）。
    private(set) var statusItem: NSStatusItem?
    private var shown: Shown?

    struct Shown: Equatable {
        var viewer: RemoteHostServer.DesktopViewer?
        var agents: [RemoteHostServer.AgentViewer]
    }

    init(server: RemoteHostServer) {
        self.server = server
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = server.desktopViewer
            _ = server.agentViewers
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.update()
                    self?.observe()
                }
            }
        }
        update()
    }

    private func update() {
        let current = Shown(viewer: server.desktopViewer, agents: server.agentViewers)
        guard current.viewer != nil || !current.agents.isEmpty else {
            close()
            return
        }
        guard current != shown else { return }
        shown = current
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let summary = Self.summary(current)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: Self.symbol(current), accessibilityDescription: summary)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
            button.toolTip = summary
        }
        let server = self.server
        item.menu = Self.makeMenu(current, onDisconnect: {
            server.endDesktop(reason: String(localized: "已在 Mac 上断开"))
        }, onStopAgent: { agent in
            server.endComputerUse(connection: agent.connection, channel: agent.channel)
        })
        statusItem = item
    }

    private func close() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
        shown = nil
    }

    // MARK: - 菜单

    /// 菜单栏图标点开的内容：人的那组在前，程序的每个会话一组。状态行不可点（系统菜单栏的惯例），只有「断开」「停止」能点。
    static func makeMenu(_ shown: Shown,
                         onDisconnect: @escaping @MainActor () -> Void,
                         onStopAgent: @escaping @MainActor (RemoteHostServer.AgentViewer) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let viewer = shown.viewer {
            menu.addItem(statusLine(title(viewer), subtitle: help(viewer), symbol: symbol(viewer)))
            if viewer.hasAudio {
                menu.addItem(statusLine(String(localized: "正在传输这台 Mac 的声音"), subtitle: nil,
                                        symbol: "speaker.wave.2.fill"))
            }
            menu.addItem(actionItem(String(localized: "断开"), run: onDisconnect))
        }
        for agent in shown.agents {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(statusLine(agentTitle(agent), subtitle: agentHelp(agent), symbol: agentSymbol))
            menu.addItem(actionItem(String(localized: "停止"), run: { onStopAgent(agent) }))
        }
        return menu
    }

    private static func statusLine(_ title: String, subtitle: String?, symbol: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.subtitle = subtitle
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = false
        return item
    }

    private static func actionItem(_ title: String, run: @escaping @MainActor () -> Void) -> NSMenuItem {
        let action = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire(_:)), keyEquivalent: "")
        // `target` 是弱引用：由 `representedObject` 持有，菜单在、动作就在。
        item.representedObject = action
        item.target = action
        return item
    }

    private final class MenuAction: NSObject {
        let run: @MainActor () -> Void
        init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        @objc func fire(_ sender: Any?) { run() }
    }

    // MARK: - 文案与图标

    /// 菜单栏图标的提示与无障碍描述：每个在看 / 在操作的一行。
    static func summary(_ shown: Shown) -> String {
        ((shown.viewer.map { [title($0)] } ?? []) + shown.agents.map(agentTitle)).joined(separator: "\n")
    }

    /// 菜单栏上显示谁的图标：有人在看就按人的（控制 / 查看），只剩程序时显示程序的。
    static func symbol(_ shown: Shown) -> String {
        shown.viewer.map(symbol) ?? agentSymbol
    }

    static func symbol(_ viewer: RemoteHostServer.DesktopViewer) -> String {
        viewer.isControlling ? "hand.point.up.left.fill" : "eye.fill"
    }

    static let agentSymbol = "cursorarrow.motionlines"

    /// 旁观的写「正在观看」（它只看，不操作），控制过的写「正在控制」，其余「正在查看」。
    static func title(_ viewer: RemoteHostServer.DesktopViewer) -> String {
        if viewer.isWatching { return String(localized: "\(viewer.deviceName) 正在观看这台 Mac") }
        return viewer.isControlling ? String(localized: "\(viewer.deviceName) 正在控制这台 Mac")
                                    : String(localized: "\(viewer.deviceName) 正在查看这台 Mac 的屏幕")
    }

    static func help(_ viewer: RemoteHostServer.DesktopViewer) -> String {
        if viewer.isWatching { return String(localized: "仅观看画面，不能操作这台 Mac") }
        return viewer.canControl ? String(localized: "可移动鼠标、点按和输入")
                                 : String(localized: "仅可查看，不能操作")
    }

    static func agentTitle(_ agent: RemoteHostServer.AgentViewer) -> String {
        String(localized: "「\(agent.deviceName)」上的 \(agent.agentName) 正在操作这台 Mac")
    }

    static func agentHelp(_ agent: RemoteHostServer.AgentViewer) -> String {
        agent.canControl ? String(localized: "程序可以截图、移动鼠标、点按与打字。点「停止」立即结束")
                         : String(localized: "程序只能截图，不能操作。点「停止」立即结束")
    }
}
