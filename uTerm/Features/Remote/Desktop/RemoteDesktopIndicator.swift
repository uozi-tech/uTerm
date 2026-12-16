import AppKit
import SwiftUI
import UDesignKit

/// 有手机在看 / 控制这台 Mac 的屏幕时，屏幕顶部正中常驻一条指示：「×× 正在查看 / 控制这台 Mac · 断开」。
/// 有程序在操作屏幕（computer use）时另起一条：「××上的 claude 正在操作这台 Mac · 停止」，和人的那条并列。
///
/// 做成独立的浮动 `NSPanel`（同 `RemotePairingPrompt` 的理由：uTerm 常以无窗口的后台模式运行）。
/// 所有桌面空间、全屏 app 之上都可见，不抢焦点；点「断开」立即结束桌面流。
/// 它本身也会被采进画面，手机上同样看得到——这正好让手机那头知道 Mac 上有提示。
@MainActor
final class RemoteDesktopIndicator {
    private let server: RemoteHostServer
    private var panel: NSPanel?
    private var shown: Shown?
    /// 区分「远端注入指针」与「Mac 本机实体鼠标」：
    /// 远端操作期间让悬浮指示胶囊点击穿透（`ignoresMouseEvents = true`），绝不挡住顶部 Chrome 标签栏或被远端误点「断开」；
    /// 一旦检测到 Mac 本机实体鼠标移动（无远端注入标记），立刻恢复可点击，本机用户随时能点「断开」。
    private var pointerMonitor: Any?
    private var reenableClickThroughTask: Task<Void, Never>?

    private struct Shown: Equatable {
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
        show(current)
    }

    private func show(_ current: Shown) {
        shown = current
        let server = self.server
        let content = RemoteHostIndicatorView(viewer: current.viewer, agents: current.agents, onDisconnect: {
            server.endDesktop(reason: String(localized: "已在 Mac 上断开"))
        }, onStopAgent: { agent in
            server.endComputerUse(connection: agent.connection, channel: agent.channel)
        })
        let hosting = NSHostingView(rootView: content)
        let size = hosting.fittingSize
        let panel = self.panel ?? Self.makePanel()
        panel.contentView = hosting
        panel.setContentSize(size)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            // 胶囊离菜单栏 8 点；面板上沿多出来的是阴影留白，可以伸进菜单栏那一条。
            let top = RemoteDesktopIndicatorView.shadowInsets.top
            panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height + top - 8))
        }
        panel.ignoresMouseEvents = (current.viewer?.canControl == true)
        panel.orderFrontRegardless()
        self.panel = panel
        installPointerMonitorIfNeeded()
    }

    private func installPointerMonitorIfNeeded() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
            let isRemoteInjected = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == RemoteInjectedEvent.userDataTag
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleHostPointerEvent(isRemoteInjected: isRemoteInjected)
                }
            }
        }
    }

    private func handleHostPointerEvent(isRemoteInjected: Bool) {
        guard let panel else { return }
        if isRemoteInjected {
            reenableClickThroughTask?.cancel()
            reenableClickThroughTask = nil
            if !panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = true
            }
        } else {
            // 本机实体鼠标动了：立刻允许点击「断开」，5 秒无实体操作且仍在被远控时再恢复穿透。
            if panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            }
            reenableClickThroughTask?.cancel()
            reenableClickThroughTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, let panel = self.panel,
                      self.shown?.viewer?.canControl == true else { return }
                panel.ignoresMouseEvents = true
            }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 不用窗口阴影：系统给透明无边框窗口画阴影时会沿内容形状描一圈亮边（看起来就是描边）。
        // 阴影由 SwiftUI 自己画，见 `RemoteDesktopIndicatorView`。
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        return panel
    }

    private func close() {
        reenableClickThroughTask?.cancel()
        reenableClickThroughTask = nil
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
        panel?.orderOut(nil)
        shown = nil
    }
}

/// 人的那条与程序的若干条叠在一起，阴影留白只算一次。
struct RemoteHostIndicatorView: View {
    let viewer: RemoteHostServer.DesktopViewer?
    let agents: [RemoteHostServer.AgentViewer]
    let onDisconnect: () -> Void
    let onStopAgent: (RemoteHostServer.AgentViewer) -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let viewer {
                RemoteDesktopIndicatorView(viewer: viewer, onDisconnect: onDisconnect, padsShadow: false)
            }
            ForEach(agents, id: \.channel) { agent in
                RemoteAgentIndicatorView(agent: agent) { onStopAgent(agent) }
            }
        }
        .padding(RemoteDesktopIndicatorView.shadowInsets)
    }
}

/// 一条「×× 上的 claude 正在操作这台 Mac · 停止」。点「停止」只结束这个程序会话，人的远程桌面不受影响。
struct RemoteAgentIndicatorView: View {
    let agent: RemoteHostServer.AgentViewer
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow.motionlines")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background { Circle().fill(UD.danger) }
            Text("「\(agent.deviceName)」上的 \(agent.agentName) 正在操作这台 Mac")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            Button("停止", action: onStop)
                .buttonStyle(.udPlain)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(UD.danger)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background { Capsule().fill(UD.danger.opacity(0.12)) }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background { Capsule().fill(UD.panel)
            .shadow(color: .black.opacity(0.16), radius: RemoteDesktopIndicatorView.shadowRadius,
                    y: RemoteDesktopIndicatorView.shadowOffset) }
        .fixedSize()
        .help(agent.canControl ? "程序可以截图、移动鼠标、点按与打字。点「停止」立即结束"
                               : "程序只能截图，不能操作。点「停止」立即结束")
    }
}

struct RemoteDesktopIndicatorView: View {
    let viewer: RemoteHostServer.DesktopViewer
    let onDisconnect: () -> Void
    /// 单独显示时自带阴影留白；和程序的指示叠在一起时由外层统一留。
    var padsShadow = true

    static let shadowRadius: CGFloat = 12
    static let shadowOffset: CGFloat = 4
    /// 阴影要在面板里淡完：面板按内容大小定，四周不留够，阴影会在窗口边上被截成一个矩形。
    /// 留 2.5 倍半径、再按偏移往下挪，最外一圈的不透明度才降到 1/255 以下（2 倍时还剩约 3/255，看得出来）。
    static let shadowSpread = shadowRadius * 2.5
    static let shadowInsets = EdgeInsets(top: shadowSpread - shadowOffset, leading: shadowSpread,
                                         bottom: shadowSpread + shadowOffset, trailing: shadowSpread)

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: viewer.isControlling ? "hand.point.up.left.fill" : "eye.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background { Circle().fill(UD.danger) }
            Text(Self.title(viewer))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            if viewer.hasAudio {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(UD.text3)
                    .help("正在传输这台 Mac 的声音")
                    .accessibilityLabel("含声音")
            }
            Button("断开", action: onDisconnect)
                .buttonStyle(.udPlain)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(UD.danger)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background { Capsule().fill(UD.danger.opacity(0.12)) }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background { Capsule().fill(UD.panel)
            .shadow(color: .black.opacity(0.16), radius: Self.shadowRadius, y: Self.shadowOffset) }
        .fixedSize()
        .padding(padsShadow ? Self.shadowInsets : EdgeInsets())
        .help(Self.help(viewer))
    }

    /// 指示条上的一句：旁观的写「正在观看」（它只看，不操作），控制过的写「正在控制」，其余「正在查看」。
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
}
