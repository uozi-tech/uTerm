import AppKit
import SwiftUI
import UDesignKit

/// 设置 › 远程控制 › 已配对的设备：扫码配对（开着远程控制时）与已信任设备列表（可撤销）。
struct RemotePairedDevicesGroup: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server
    /// 正在改名的设备与输入框里的字。
    @State private var renaming: RemotePeer?
    @State private var renameText = ""
    /// 改名没存上（钥匙串写入失败等）时的原因。
    @State private var renameError: String?
    /// 等确认的撤销：撤销会拉黑设备，要回到这台 Mac 上重新配对，菜单点一下不能直接生效。
    @State private var revoking: PendingRevoke?
    /// 单独的开关：对话框收起时 `revoking` 留着，标题不会在退场动画里变成空的。
    @State private var confirmingRevoke = false

    private struct PendingRevoke {
        let peer: RemotePeer
        /// 连同一组一起撤（经担保添加的几台）时是那一组的台数；只撤这一台为 nil。
        let familyCount: Int?
    }

    var body: some View {
        SettingsGroup(title: String(localized: "已配对的设备"),
                      footer: String(localized: "配对过的设备才能连接这台 Mac：在这里扫码或审批，或者打开上面的开关，由同一个人已配对的设备替它开通。同一 Apple ID 本身不算数。撤销后这台设备要重新配对。")) {
            if settings.isEnabled {
                SettingsListRow(icon: "qrcode", tint: UD.accent, title: String(localized: "扫码配对"),
                                subtitle: RemoteControlPresentation.pairingHint(hasInvitation: server.pairingInvitation != nil)) {
                    if server.pairingInvitation == nil {
                        UDButton(title: String(localized: "显示二维码"), style: .secondary) { server.showPairingInvitation() }
                    } else {
                        HStack(spacing: 8) {
                            UDButton(title: String(localized: "拷贝链接"), style: .secondary) {
                                guard let invitation = server.pairingInvitation else { return }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                            }
                            UDButton(title: String(localized: "收起", comment: "收起展开的内容"), style: .secondary) { server.cancelPairingInvitation() }
                        }
                    }
                }
                if let invitation = server.pairingInvitation {
                    SettingsCenteredBlock(caption: RemoteControlPresentation.invitationCaption(relayName: invitation.relay?.name)) {
                        PairingQRCode(text: invitation.url.absoluteString)
                    }
                    .settingsDivider(inset: nil)
                }
            }
            SettingsRow(label: String(localized: "允许已配对的设备开通主人的其它设备"),
                        hint: String(localized: "比如配对过的 iPhone 可以替同一个人的 iPad 开通，不用再到这台 Mac 上配对。新设备只能拿到 iPhone 已有的权限，每次开通都会通知你。")) {
                UDToggle(Binding(get: { settings.isDeviceVouchingEnabled }, set: { settings.isDeviceVouchingEnabled = $0 }))
            }
            if server.trustedPeers.isEmpty {
                SettingsEmptyRow(symbol: "iphone.slash", text: String(localized: "还没有配对的设备"))
            } else {
                ForEach(server.trustedPeers) { peer in
                    let online = server.connectedPeerIDs.contains(peer.id)
                    SettingsListRow(icon: settingsDeviceSymbol(for: peer),
                                    tint: online ? UD.success : UD.accent,
                                    title: peer.displayName,
                                    subtitle: subtitle(for: peer, online: online)) {
                        SettingsMoreMenu(items: menuItems(for: peer), help: String(localized: "撤销后这台设备要重新配对才能连接"))
                    }
                }
            }
        }
        .alert("重命名设备", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(renaming?.name ?? "", text: $renameText)
            Button("取消", role: .cancel) { renaming = nil }
            Button("保存") {
                if let peer = renaming {
                    do {
                        try server.rename(peer.id, to: renameText)
                    } catch {
                        renameError = error.localizedDescription
                    }
                }
                renaming = nil
            }
        } message: {
            Text("只改这台 Mac 上显示的名称；留空则恢复为设备上报的名称。")
        }
        .alert("无法重命名设备", isPresented: Binding(get: { renameError != nil }, set: { if !$0 { renameError = nil } })) {
            Button("好", role: .cancel) { renameError = nil }
        } message: {
            Text(renameError ?? "")
        }
        .confirmationDialog(revokeTitle, isPresented: $confirmingRevoke, presenting: revoking) { pending in
            Button(String(localized: "撤销配对", comment: "确认撤销已配对设备的按钮"), role: .destructive) {
                if pending.familyCount != nil {
                    server.revokeFamily(of: pending.peer.id)
                } else {
                    server.revoke(pending.peer.id)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { pending in
            Text(pending.familyCount == nil
                 ? String(localized: "撤销后这台设备不能再连接这台 Mac，要回到这台 Mac 上重新配对。", comment: "撤销配对的确认说明")
                 : String(localized: "撤销后这几台设备都不能再连接这台 Mac，要回到这台 Mac 上重新配对。", comment: "撤销同一组设备的确认说明"))
        }
    }

    private var revokeTitle: String {
        guard let revoking else { return "" }
        if let count = revoking.familyCount {
            return String(localized: "撤销同一组的 \(count) 台设备？", comment: "撤销同一组设备的确认标题")
        }
        return String(localized: "撤销「\(revoking.peer.displayName)」的配对？", comment: "撤销配对的确认标题")
    }

    private func menuItems(for peer: RemotePeer) -> [UDMenuItem] {
        var items = [
            UDMenuItem(label: String(localized: "重命名…"), systemImage: "pencil") {
                renameText = peer.displayName
                renaming = peer
            },
            UDMenuItem(label: String(localized: "撤销配对…"), systemImage: "xmark.circle", danger: true) {
                revoking = PendingRevoke(peer: peer, familyCount: nil)
                confirmingRevoke = true
            },
        ]
        // 同一个人的几台设备（经担保添加的）可以一起撤掉。
        let family = server.familyMembers(of: peer.id)
        if family.count > 1 {
            items.append(UDMenuItem(label: String(localized: "撤销同一组的 \(family.count) 台设备…"),
                                    systemImage: "xmark.circle.fill", danger: true) {
                revoking = PendingRevoke(peer: peer, familyCount: family.count)
                confirmingRevoke = true
            })
        }
        return items
    }

    /// 手机只在真的用着（远控面板 / 终端 / 桌面）时才和 Mac 保持连接，没连接不等于「离线」，
    /// 所以只在有连接时标「已连接」，平时只显示配对日期。
    /// 照系统「设置 › Apple 账户」的设备列表：标题是名字，副标题先写机型（与标题相同则省掉），几台同款也分得开。
    private func subtitle(for peer: RemotePeer, online: Bool) -> String {
        let paired = peer.pairedAt.formatted(date: .abbreviated, time: .omitted)
        var parts = [peer.modelDetail, String(localized: "配对于 \(paired)")].compactMap(\.self)
        if let vouch = server.peerVouches[peer.id] {
            if vouch.isFromDeviceGroup(hostID: server.localID) {
                parts.append(String(localized: "由设备组添加"))
            } else {
                // 同组撤销后担保者已经不在、来路挂在它自己身上（`RemoteVouchPolicy.reanchor`）：写当初添加它的那台。
                let voucher = server.trustedPeers.first { $0.id == vouch.vouchedBy && $0.id != peer.id }?.displayName
                    ?? vouch.voucherName
                parts.append(String(localized: "由「\(voucher)」添加"))
            }
        }
        if online { parts.append(String(localized: "已连接")) }
        return parts.joined(separator: " · ")
    }
}
