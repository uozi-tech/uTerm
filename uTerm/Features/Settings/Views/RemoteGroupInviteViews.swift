import AppKit
import SwiftUI
import UDesignKit

/// 「我的设备」里邀请其他 Apple ID 的设备（docs/remote-cross-account-group-research.md）：一组两行——出示邀请（二维码 +
/// 链接）、用别的设备出示的邀请链接加入。状态与文案在共享的 `RemoteDeviceGroupService` / `RemoteDeviceGroupCopy`。
struct RemoteGroupInviteGroup: View {
    @Environment(RemoteDeviceGroupService.self) private var service
    @State private var shown: RemoteGroupInvitation?
    @State private var pasting = false
    @State private var failure: String?

    var body: some View {
        SettingsGroup(title: RemoteDeviceGroupCopy.inviteHeader, footer: RemoteDeviceGroupCopy.inviteFooter) {
            if let failure {
                SettingsInlineNote(tone: .warning, text: failure)
            }
            SettingsListRow(icon: "qrcode", tint: UD.accentInk, title: RemoteDeviceGroupCopy.inviteRowTitle) {
                UDButton(title: RemoteDeviceGroupCopy.inviteAction, style: .secondary) { invite() }
            }
            SettingsListRow(icon: "link", tint: UD.accentInk, title: RemoteDeviceGroupCopy.joinWithInviteRowTitle) {
                UDButton(title: String(localized: "粘贴链接…"), style: .secondary) { pasting = true }
                    .disabled(isJoining)
            }
        }
        .sheet(item: $shown) { invitation in
            RemoteGroupInviteSheet(invitation: invitation) { shown = nil }
        }
        .sheet(isPresented: $pasting) {
            RemoteGroupInvitePasteSheet { invitation in
                pasting = false
                if let invitation { service.pendingInvitation = invitation }
            }
        }
    }

    private var isJoining: Bool {
        if case .showingCode = service.model?.joinState { return true }
        return false
    }

    private func invite() {
        do {
            shown = try service.makeInvitation()
            failure = nil
        } catch {
            failure = RemoteDeviceGroupCopy.inviteUnavailable
        }
    }
}

/// 出示的邀请：二维码、拷贝链接、有效期；没有默认中继时说一句只能在同一局域网里用。
struct RemoteGroupInviteSheet: View {
    let invitation: RemoteGroupInvitation
    let onDone: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(spacing: 14) {
            Text(RemoteDeviceGroupCopy.inviteTitle)
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(UD.text)
            PairingQRCode(text: invitation.url.absoluteString)
            Text(RemoteDeviceGroupCopy.inviteCaption(minutes: Int(RemoteGroupInvitation.lifetime / 60)))
                .font(.system(size: 12)).foregroundStyle(UD.text2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if invitation.relay == nil {
                SettingsInlineNote(tone: .neutral, text: RemoteDeviceGroupCopy.inviteLANOnly)
            }
            HStack {
                UDButton(title: copied ? RemoteDeviceGroupCopy.linkCopied : RemoteDeviceGroupCopy.copyLink, style: .secondary) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                    copied = true
                }
                Spacer()
                UDButton(title: String(localized: "完成")) { onDone() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(UD.bg)
    }
}

/// 粘贴别的设备出示的邀请链接。认得出是邀请才能点「继续」，之后由「我的设备」那一页确认（`pendingInvitation`）。
struct RemoteGroupInvitePasteSheet: View {
    let onDone: (RemoteGroupInvitation?) -> Void
    @State private var text = ""

    private var invitation: RemoteGroupInvitation? { RemoteGroupInvitation(scanned: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(RemoteDeviceGroupCopy.pasteInviteTitle)
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(UD.text)
            UDTextField(placeholder: "uterm://join?…", text: $text)
            if !text.isEmpty, invitation == nil {
                SettingsInlineNote(tone: .warning, text: RemoteDeviceGroupCopy.invalidInvite)
            } else {
                Text(RemoteDeviceGroupCopy.pasteInviteHint)
                    .font(.system(size: 12)).foregroundStyle(UD.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消", comment: "取消操作的按钮"), style: .secondary) { onDone(nil) }
                    .keyboardShortcut(.cancelAction)
                UDButton(title: String(localized: "继续")) { onDone(invitation) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(invitation == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(UD.bg)
    }
}

/// 打开了一份邀请（链接、粘贴）时的确认：「通过「X」的邀请加入设备组？」。挂在「我的设备」那一页上：确认后验证码就显示在那一页。
struct RemoteGroupInviteConfirmation: ViewModifier {
    @Environment(RemoteDeviceGroupService.self) private var service
    @State private var failure: String?

    func body(content: Content) -> some View {
        content
            .alert(service.pendingInvitation.map(RemoteDeviceGroupCopy.acceptTitle) ?? "",
                   isPresented: Binding(get: { service.pendingInvitation != nil },
                                        set: { if !$0 { service.pendingInvitation = nil } }),
                   presenting: service.pendingInvitation) { invitation in
                Button("取消", role: .cancel) { service.pendingInvitation = nil }
                Button(String(localized: "加入", comment: "加入设备组")) { accept(invitation) }
            } message: { invitation in
                Text(RemoteDeviceGroupCopy.acceptMessage(invitation, leavesCurrentGroup: service.model?.isInGroup ?? false))
            }
            .alert(RemoteDeviceGroupCopy.failedTitle, isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button(String(localized: "好", comment: "确认提示的按钮（OK）"), role: .cancel) { failure = nil }
            } message: {
                Text(failure ?? "")
            }
    }

    private func accept(_ invitation: RemoteGroupInvitation) {
        do {
            try service.acceptInvitation(invitation)
        } catch {
            failure = RemoteDeviceGroupCopy.invitationError(error, inviter: invitation.inviter.name)
        }
    }
}
