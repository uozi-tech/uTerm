import AppKit
import UDesignKit

/// 「我的设备」里邀请其他 Apple ID 的设备（docs/remote-cross-account-group-research.md）：一组两行——出示邀请（二维码 +
/// 链接）、用别的设备出示的邀请链接加入。状态与文案在共享的 `RemoteDeviceGroupService` / `RemoteDeviceGroupCopy`。
final class RemoteGroupInviteGroup: SettingsSectionView {
    init(service: RemoteDeviceGroupService) {
        super.init()
        let failure = SlotView()
        let invite = UDButtonView(RemoteDeviceGroupCopy.inviteAction, style: .secondary) { [weak self] in
            do {
                RemoteGroupInviteSheet(invitation: try service.makeInvitation()).present(on: self?.window)
                failure.show(nil)
            } catch {
                failure.show(UDSettingsNoteView(tone: .warning, text: RemoteDeviceGroupCopy.inviteUnavailable))
            }
        }
        let paste = UDButtonView(String(localized: "粘贴链接…"), style: .secondary) { [weak self] in
            RemoteGroupInvitePasteSheet { service.pendingInvitation = $0 }.present(on: self?.window)
        }
        observe { paste.isEnabled = if case .showingCode = service.model?.joinState { false } else { true } }
        func row(_ symbol: String, _ title: String, _ button: NSView) -> NSView {
            UDSettingsListRowView(icon: .symbol(symbol), tint: UDNSColor.accentInk, title: title, trailing: [button])
        }
        install([UDSettingsGroupView(title: RemoteDeviceGroupCopy.inviteHeader, rows: [
            failure, row("qrcode", RemoteDeviceGroupCopy.inviteRowTitle, invite), row("link", RemoteDeviceGroupCopy.joinWithInviteRowTitle, paste),
        ], footer: RemoteDeviceGroupCopy.inviteFooter)])
    }
}

/// 出示的邀请：二维码、拷贝链接、有效期；没有默认中继时说一句只能在同一局域网里用。
final class RemoteGroupInviteSheet: SheetPage {
    init(invitation: RemoteGroupInvitation) {
        super.init(width: 380)
        let title = Self.title(RemoteDeviceGroupCopy.inviteTitle)
        title.alignment = .center
        var rows: [NSView] = [title, PairingQRCodeView(text: invitation.url.absoluteString,
                                                       caption: RemoteDeviceGroupCopy.inviteCaption(minutes: Int(RemoteGroupInvitation.lifetime / 60)))]
        if invitation.relay == nil { rows.append(UDSettingsNoteView(tone: .neutral, text: RemoteDeviceGroupCopy.inviteLANOnly)) }
        rows.append(UDDialogStack.row([UDButtonView.copy(title: RemoteDeviceGroupCopy.copyLink) { invitation.url.absoluteString }, UDDialogStack.spacer(),
                                       defaultButton(String(localized: "完成"))]))
        setContent(rows)
    }
}

/// 粘贴别的设备出示的邀请链接。认得出是邀请才能点「继续」，之后由「我的设备」那一页确认（`pendingInvitation`）。
final class RemoteGroupInvitePasteSheet: SheetPage {
    init(onDone: @escaping (RemoteGroupInvitation) -> Void) {
        super.init(width: 420)
        let field = UDTextFieldView(placeholder: "uterm://join?…"), hint = SlotView()
        field.setAccessibilityLabel(RemoteDeviceGroupCopy.pasteInviteTitle)
        let proceed = defaultButton(String(localized: "继续")) { [weak self] in
            guard let invitation = RemoteGroupInvitation(scanned: field.text) else { return }
            self?.onDismiss = { onDone(invitation) }
            self?.dismiss()
        }
        let refresh = { (text: String) in
            let isValid = RemoteGroupInvitation(scanned: text) != nil
            proceed.isEnabled = isValid
            hint.show(text.isEmpty || isValid ? UDLabel(RemoteDeviceGroupCopy.pasteInviteHint, style: .note, color: UDNSColor.text2, yieldsWidth: true)
                                              : UDSettingsNoteView(tone: .warning, text: RemoteDeviceGroupCopy.invalidInvite))
        }
        field.onChange = refresh
        refresh("")
        setContent([Self.title(RemoteDeviceGroupCopy.pasteInviteTitle), field, hint, Self.buttons([cancelButton(), proceed])], spacing: 12)
    }
}
