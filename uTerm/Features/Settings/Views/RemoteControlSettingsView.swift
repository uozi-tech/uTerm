import SwiftUI
import UDesignKit

/// 设置 · 远程控制：总开关与监听状态、能力（本机终端 / 远程桌面及其授权）、公网接入与放行的设备、
/// 已配对的设备（可撤销）、Provider（`Features/Provider/Mac/ProviderSettingsGroup`）。从「高级」里拆出来单独成页：项多、而且都是要用户明确打开的权限。
/// 各组在同目录的 `Remote*Group.swift` 里；状态文案与图标在 `RemoteControlPresentation`。
struct RemoteControlSettingsView: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server

    @State private var accessError: String?
    @State private var portText = ""
    @State private var connectingPhone = false

    var body: some View {
        SettingsScroll {
            SettingsPageHeader(title: String(localized: "远程控制"), subtitle: String(localized: "让 iPhone、iPad 接入这台 Mac"))

            SettingsGroup(title: String(localized: "远程控制"),
                          footer: String(localized: "打开后，同一局域网里配对过的设备可以接入这台 Mac 上已打开的终端，接入期间终端按对方的尺寸运行。每台设备第一次连接都要配对，同一 Apple ID 本身不算数：在这台 Mac 上核对 6 位数字后点「允许」、扫二维码，或由同一个人已配对的设备替它开通。")) {
                SettingsRow(label: String(localized: "允许手机远程控制")) {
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
                }
            }
            if settings.isEnabled {
                RemoteCapabilitiesGroup()
                if let status = server.customStatus {
                    SettingsGroup(title: String(localized: "自定义直连"),
                                  footer: String(localized: "允许勾选的设备通过 Surge Ponte 或 VPN 连接。请在主控设备的「我的 Mac」中填写地址，例如 macmini.sgponte:\(String(settings.customPort))。")) {
                        portRow
                        if case .failed(let message) = status {
                            SettingsRow(label: String(localized: "连接失败"), hint: message) {
                                UDButton(title: String(localized: "选择可用端口"), style: .secondary) {
                                    server.chooseCustomPort()
                                }
                            }
                        }
                        if server.trustedPeers.isEmpty {
                            SettingsEmptyRow(symbol: "iphone.slash", text: String(localized: "还没有配对的设备"))
                        }
                        ForEach(server.internetAccessCandidates) { peer in
                            SettingsListRow(icon: settingsDeviceSymbol(for: peer), tint: UD.accent,
                                            title: peer.displayName, subtitle: peer.modelDetail) {
                                UDToggle(Binding(get: { peer.allowsCustomAccess == true }, set: { allowed in
                                    accessError = nil
                                    Task {
                                        do { try await server.setCustomAccess(peer.id, publicKey: peer.publicKey, allowed: allowed) }
                                        catch { accessError = error.localizedDescription }
                                    }
                                }))
                            }
                        }
                        if let accessError { SettingsInlineNote(tone: .danger, text: accessError) }
                    }
                }
                RemoteInternetGroup()
            }
            RemotePairedDevicesGroup()
            RemoteMyDevicesGroup()
            ProviderSettingsGroup()
        }
        .sheet(isPresented: $connectingPhone) { RemoteConnectPhoneSheet() }
    }

    private var portRow: some View {
        let port = RemoteConstants.parseCustomPort(portText)
        return SettingsRow(label: String(localized: "本机监听端口"),
                           hint: port == nil ? String(localized: "端口需在 1–65535 之间") : nil) {
            HStack(spacing: 8) {
                UDTextField(placeholder: String(RemoteConstants.customPort), text: $portText,
                            errorMessage: port == nil ? "" : nil)
                    .frame(width: 88)
                UDButton(title: String(localized: "保存"), style: .secondary) {
                    if let port { settings.setCustomPort(port) }
                }
                .disabled(port == nil || port == settings.customPort)
            }
        }
        .onChange(of: settings.customPort, initial: true) { _, port in portText = String(port) }
    }
}
