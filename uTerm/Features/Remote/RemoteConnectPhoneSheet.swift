import AppKit
import SwiftUI
import UDesignKit

/// 「连接手机」：一步到二维码。远程控制没开时顺带打开（面板上写明），然后出示一张配对邀请。
///
/// 两个入口共用：设置 › 远程控制 的第一组、欢迎窗口「我的 Mac」页。手机扫码配上之后这里换成「已配对」。
struct RemoteConnectPhoneSheet: View {
    @Environment(RemoteControlSettings.self) private var settings
    @Environment(RemoteHostServer.self) private var server
    @Environment(\.dismiss) private var dismiss

    /// 这次是不是由面板打开的远程控制（要告诉用户）。
    @State private var enabledHere = false
    /// 打开面板时已经配对的设备：之后多出来的就是刚扫码配上的。
    @State private var knownPeers: Set<UUID>?
    /// 邀请一直没出来（远控进程没起来等）。
    @State private var failed = false

    /// 等邀请出来的时间；过了就报失败，不一直转圈。
    static let invitationWait: Duration = .seconds(8)

    private var newPeer: RemotePeer? {
        guard let knownPeers else { return nil }
        return server.trustedPeers.first { !knownPeers.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 14) {
            Text("连接手机").font(.system(size: 15, weight: .semibold)).foregroundStyle(UD.text)
            if let newPeer {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(UD.success)
                    .padding(.top, 8)
                Text("已配对「\(newPeer.displayName)」").font(.system(size: 13)).foregroundStyle(UD.text)
            } else if let invitation = server.pairingInvitation {
                PairingQRCode(text: invitation.url.absoluteString)
                Text(RemoteConnectPhoneCopy.caption(hasRelay: invitation.relay != nil, enabledHere: enabledHere))
                    .font(.system(size: 12)).foregroundStyle(UD.text3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else if failed {
                SettingsInlineNote(tone: .danger, text: String(localized: "无法生成二维码"))
            } else {
                ProgressView().controlSize(.small).frame(width: 224, height: 224)
            }
            HStack(spacing: 8) {
                if newPeer == nil, let invitation = server.pairingInvitation {
                    UDButton(title: String(localized: "拷贝链接"), style: .secondary) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                    }
                } else if failed {
                    UDButton(title: String(localized: "重试"), style: .secondary) { failed = false }
                }
                UDButton(title: String(localized: "完成"), style: .primary) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 320)
        .task(id: failed) {
            guard !failed else { return }
            if knownPeers == nil { knownPeers = Set(server.trustedPeers.map(\.id)) }
            if !settings.isEnabled {
                settings.isEnabled = true
                enabledHere = true
            }
            // 刚打开总开关时服务（或远控进程）还在起来：隔一会儿再要一次，直到邀请出来。
            let deadline = ContinuousClock.now + Self.invitationWait
            while server.pairingInvitation == nil, !Task.isCancelled {
                server.showPairingInvitation()
                try? await Task.sleep(for: .milliseconds(400))
                if server.pairingInvitation == nil, ContinuousClock.now > deadline {
                    failed = true
                    return
                }
            }
        }
    }
}

nonisolated enum RemoteConnectPhoneCopy {
    /// 二维码下面的一两句：有效期；邀请没带中继时说明只能在同一局域网里用；由面板打开了远程控制时说一声。
    static func caption(hasRelay: Bool, enabledHere: Bool) -> String {
        var lines = [String(localized: "用手机上的 uTerm 扫描。10 分钟内有效，仅可使用一次。")]
        if !hasRelay { lines.append(String(localized: "手机需在同一局域网。")) }
        if enabledHere { lines.append(String(localized: "已开启远程控制。")) }
        return lines.joined(separator: "\n")
    }
}
