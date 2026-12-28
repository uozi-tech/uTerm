import AppKit
import SwiftData
import SwiftUI
import UDesignKit

/// 设置 · 远程控制：别的设备控制这台 Mac 要用到的东西，按用到的频率从上往下排——
/// 总开关与「连接手机」、还缺的系统授权、已配对的设备、公网接入（中继）、高级。
///
/// 这台 Mac 去控制别人用的（设备组「我的设备」、Provider 账户）不在这里：各在「我的 Mac」页与「Provider」页。
/// 配对即授权：配对过的设备能走局域网、公网、自定义直连任何一条路，不再逐台放行（2026-12 用户反馈整改）。
/// 各组在同目录的 `Remote*Group.swift` 里；状态文案与图标在 `RemoteControlPresentation`。
struct RemoteControlSettingsView: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server
    @Environment(TerminalSessionRegistry.self) private var registry
    @Environment(ControlSettings.self) private var control
    @Environment(\.modelContext) private var modelContext
    @Environment(\.preferencesStore) private var store

    var body: some View {
        AppKitHost {
            RemoteControlSettingsPage(
                RemoteSettingsContext(settings: settings, server: server, registry: registry, control: control,
                                      modelContext: modelContext, store: store)
            )
        }
    }
}

/// 远程控制这一页各组要用到的东西。
struct RemoteSettingsContext {
    let settings: RemoteControlSettings
    let server: RemoteHostServer
    let registry: TerminalSessionRegistry
    let control: ControlSettings
    let modelContext: ModelContext
    let store: UserDefaults
}

private final class RemoteControlSettingsPage: SettingsPage {
    private let context: RemoteSettingsContext
    private let permissions = RemoteDesktopPermissionState()

    init(_ context: RemoteSettingsContext) {
        self.context = context
        super.init(title: String(localized: "远程控制"), subtitle: String(localized: "允许其他设备控制这台 Mac"))
        let settings = context.settings
        let permissionsGroup = RemotePermissionsGroup(permissions: permissions)
        let internet = RemoteInternetGroup(context)
        let advanced = RemoteAdvancedGroup(context)
        install([mainGroup(), permissionsGroup, RemotePairedDevicesGroup(server: context.server), internet, advanced])

        observe { [weak permissionsGroup, permissions] in
            permissionsGroup?.isHidden = !(settings.isEnabled && permissions.needsAttention(desktopEnabled: settings.isDesktopEnabled))
        }
        observe { [weak internet, weak advanced] in
            internet?.isHidden = !settings.isEnabled
            advanced?.isHidden = !settings.isEnabled
        }
        observe({ settings.isEnabled && settings.isDesktopEnabled }, apply: { [weak self] _ in self?.refreshPermissions() })
        on(NSApplication.didBecomeActiveNotification) { [weak self] in self?.refreshPermissions() }
        on(.remoteLockUnlockStateDidChange) { [weak self] in self?.refreshPermissions() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func refreshPermissions() {
        guard context.settings.isEnabled, context.settings.isDesktopEnabled else { return }
        permissions.agent = context.server.agent
        Task { [permissions] in await permissions.refresh() }
    }

    private func mainGroup() -> NSView {
        let settings = context.settings, server = context.server
        let state = SlotView(), viewer = SlotView()
        let status = UDSettingsRowView(String(localized: "状态", comment: "设置项：当前状态"), trailing: state)
        observe { [weak status] in
            status?.isHidden = !settings.isEnabled
            guard settings.isEnabled else { return }
            let look = RemoteControlPresentation.serverStatus(server.status, hasConnectedDevices: !server.connectedDevices.isEmpty)
            state.show(UDSettingsStatusView(symbol: look.symbol, tone: look.tone.udTone, text: server.status.label))
            status?.hint = RemoteControlPresentation.connectedHint(server.connectedDevices)
        }
        // 有设备在看屏幕时的一行：谁、在做什么，和「断开」。放在第一组里，开着就看得到。
        observe { viewer.show(settings.isEnabled ? server.desktopViewer.map { Self.viewerRow($0, server: server) } : nil) }
        return UDSettingsGroupView(rows: [
            UDSettingsRowView(String(localized: "允许远程控制这台 Mac"),
                              trailing: toggle(get: { settings.isEnabled }, set: { settings.isEnabled = $0 })),
            UDSettingsRowView(String(localized: "连接手机"),
                              trailing: UDButtonView(String(localized: "显示二维码"), style: .secondary) { [weak self] in
                                  RemoteConnectPhoneSheet(settings: settings, server: server).present(on: self?.window)
                              }),
            status, viewer,
        ], footer: String(localized: "仅已配对的设备可连接。"))
    }

    private static func viewerRow(_ viewer: RemoteHostServer.DesktopViewer, server: RemoteHostServer) -> NSView {
        let disconnect = UDButtonView(String(localized: "断开", comment: "断开远程桌面连接"), style: .danger) {
            server.endDesktop(reason: String(localized: "已在 Mac 上断开"))
        }
        return UDSettingsListRowView(icon: .symbol(settingsDeviceSymbol(for: viewer.deviceName)), tint: UDNSColor.caution,
                                     title: viewer.deviceName, subtitle: subtitle(viewer), trailing: [disconnect])
    }

    private static func subtitle(_ viewer: RemoteHostServer.DesktopViewer) -> String {
        if viewer.isWatching { return String(localized: "正在观看", comment: "远程桌面：主控 Mac 前的人在旁观程序操作这台 Mac") }
        var parts = [viewer.isControlling ? String(localized: "正在控制") : String(localized: "正在查看")]
        if viewer.hasAudio { parts.append(String(localized: "含声音", comment: "远程桌面观看者：同时在传声音")) }
        if !viewer.canControl { parts.append(String(localized: "只能查看（没有「\(SystemControlPermission.current.name)」授权）")) }
        return parts.joined(separator: " · ")
    }
}
