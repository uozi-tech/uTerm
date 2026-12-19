import AppKit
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

    @State private var connectingPhone = false
    @State private var permissions = RemoteDesktopPermissionState()

    private var shouldRefreshPermissions: Bool {
        settings.isEnabled && settings.isDesktopEnabled
    }

    var body: some View {
        SettingsScroll {
            SettingsPageHeader(title: String(localized: "远程控制"), subtitle: String(localized: "允许其他设备控制这台 Mac"))

            SettingsGroup(title: nil, footer: String(localized: "仅已配对的设备可连接。")) {
                SettingsRow(label: String(localized: "允许远程控制这台 Mac")) {
                    UDToggle(Bindable(settings).isEnabled)
                }
                SettingsRow(label: String(localized: "连接手机")) {
                    UDButton(title: String(localized: "显示二维码"), style: .secondary) { connectingPhone = true }
                }
                if settings.isEnabled {
                    SettingsRow(label: String(localized: "状态", comment: "设置项：当前状态"),
                                hint: RemoteControlPresentation.connectedHint(server.connectedDevices)) {
                        let status = RemoteControlPresentation.serverStatus(
                            server.status, hasConnectedDevices: !server.connectedDevices.isEmpty)
                        SettingsStatusLabel(symbol: status.symbol, tone: status.tone, text: server.status.label)
                    }
                    RemoteDesktopViewerRow()
                }
            }
            if settings.isEnabled && permissions.needsAttention(desktopEnabled: settings.isDesktopEnabled) {
                RemotePermissionsGroup(permissions: permissions)
            }
            RemotePairedDevicesGroup()
            if settings.isEnabled {
                RemoteInternetGroup()
                RemoteAdvancedGroup()
            }
        }
        // 授权查询挂在始终存在的滚动容器上，避免空 Group 的 .task 永不执行。
        .task(id: shouldRefreshPermissions) {
            guard shouldRefreshPermissions else { return }
            permissions.agent = server.agent
            await permissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard shouldRefreshPermissions else { return }
            permissions.agent = server.agent
            Task { await permissions.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteLockUnlockStateDidChange)) { _ in
            guard shouldRefreshPermissions else { return }
            permissions.agent = server.agent
            Task { await permissions.refresh() }
        }
        .sheet(isPresented: $connectingPhone) { RemoteConnectPhoneSheet() }
    }
}
