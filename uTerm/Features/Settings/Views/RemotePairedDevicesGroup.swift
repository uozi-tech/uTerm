import AppKit
import UDesignKit

/// 设置 › 远程控制 › 已配对的设备：已信任设备列表（可撤销）。配对入口是页面第一组的「连接手机」。
final class RemotePairedDevicesGroup: SettingsSectionView {
    private let server: RemoteHostServer

    init(server: RemoteHostServer) {
        self.server = server
        super.init()
        let group = UDSettingsGroupView(title: String(localized: "已配对的设备"), rows: [])
        install([group])
        observe({ [weak self] in self?.devices ?? [] }, apply: { [weak self, weak group] devices in
            guard let self else { return }
            group?.setRows(devices.isEmpty
                ? [UDSettingsEmptyRowView(symbol: "iphone.slash", text: String(localized: "还没有配对的设备"))]
                : devices.map(self.row))
        })
    }

    private struct Device {
        let peer: RemotePeer
        let online: Bool
        let subtitle: String
    }

    private var devices: [Device] {
        server.trustedPeers.map { peer in
            let online = server.connectedPeerIDs.contains(peer.id)
            return Device(peer: peer, online: online, subtitle: subtitle(for: peer, online: online))
        }
    }

    private func row(_ device: Device) -> NSView {
        let more = UDMoreButtonView(help: String(localized: "撤销后这台设备要重新配对才能连接")) { [weak self] in
            self?.menuItems(for: device.peer) ?? []
        }
        return UDSettingsListRowView(icon: .symbol(settingsDeviceSymbol(for: device.peer)),
                                     tint: device.online ? UDNSColor.success : UDNSColor.accentInk,
                                     title: device.peer.displayName, subtitle: device.subtitle, trailing: [more])
    }

    private func menuItems(for peer: RemotePeer) -> [UDMenuItem] {
        var items = [
            UDMenuItem(label: String(localized: "重命名…"), systemImage: "pencil") { [weak self] in self?.askNewName(peer) },
            UDMenuItem(label: String(localized: "撤销配对…"), systemImage: "xmark.circle", danger: true) { [weak self] in
                self?.confirmRevoke(peer, familyCount: nil)
            },
        ]
        // 同一个人的几台设备（经担保添加的）可以一起撤掉。
        let family = server.familyMembers(of: peer.id)
        if family.count > 1 {
            items.append(UDMenuItem(label: String(localized: "撤销同一组的 \(family.count) 台设备…"),
                                    systemImage: "xmark.circle.fill", danger: true) { [weak self] in
                self?.confirmRevoke(peer, familyCount: family.count)
            })
        }
        return items
    }

    private func askNewName(_ peer: RemotePeer) {
        let field = NSTextField(string: peer.displayName)
        field.placeholderString = peer.name
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        let alert = NSAlert()
        alert.messageText = String(localized: "重命名设备")
        alert.informativeText = String(localized: "仅更改这台 Mac 上显示的名称。留空恢复原名。")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "保存"))
        alert.addButton(withTitle: String(localized: "取消"))
        alert.window.initialFirstResponder = field
        present(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                try self.server.rename(peer.id, to: field.stringValue)
            } catch {
                self.explain(String(localized: "无法重命名设备"), error.localizedDescription)
            }
        }
    }

    /// 撤销会拉黑设备，要回到这台 Mac 上重新配对，菜单点一下不能直接生效。
    /// - Parameter familyCount: 连同一组一起撤（经担保添加的几台）时是那一组的台数；只撤这一台为 nil。
    private func confirmRevoke(_ peer: RemotePeer, familyCount: Int?) {
        let title = familyCount.map { String(localized: "撤销同一组的 \($0) 台设备？", comment: "撤销同一组设备的确认标题") }
            ?? String(localized: "撤销「\(peer.displayName)」的配对？", comment: "撤销配对的确认标题")
        let detail = familyCount == nil
            ? String(localized: "撤销后，这台设备需重新配对才能连接。", comment: "撤销配对的确认说明")
            : String(localized: "撤销后，这些设备需重新配对才能连接。", comment: "撤销同一组设备的确认说明")
        confirm(title, detail, action: String(localized: "撤销配对", comment: "确认撤销已配对设备的按钮"), destructive: true) { [server] in
            if familyCount != nil { server.revokeFamily(of: peer.id) } else { server.revoke(peer.id) }
        }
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
