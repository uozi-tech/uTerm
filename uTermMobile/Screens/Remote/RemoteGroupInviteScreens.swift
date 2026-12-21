import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// 「我的设备」里邀请其他 Apple ID 的设备（docs/remote-cross-account-group-research.md），同 Mac 的 `RemoteGroupInviteGroup`：
/// 出示邀请（二维码 + 链接）、扫别的设备出示的二维码、粘贴邀请链接。扫到、粘贴到的邀请交给 `service.pendingInvitation`，
/// 由根视图上的 `RemoteGroupInviteLinkHandler` 确认、显示验证码。
struct RemoteGroupInviteSection: View {
    @Environment(RemoteDeviceGroupService.self) private var service
    @State private var shown: RemoteGroupInvitation?
    @State private var scanning = false
    @State private var note: String?

    var body: some View {
        MInsetGroup(header: RemoteDeviceGroupCopy.inviteHeader, footer: note ?? RemoteDeviceGroupCopy.inviteFooter) {
            MInsetRow(icon: "qrcode", label: RemoteDeviceGroupCopy.inviteRowTitle, chevron: true) { invite() }
            MInsetRow(icon: "qrcode.viewfinder", label: RemoteDeviceGroupCopy.scanInviteTitle, chevron: true) { scanning = true }
            MInsetRow(icon: "link", label: RemoteDeviceGroupCopy.pasteInviteLink, last: true) { paste() }
        }
        .sheet(item: $shown) { invitation in
            RemoteGroupInviteCodeSheet(invitation: invitation)
                .presentationDetents([.large])
                .presentationBackground(M.canvas)
        }
        .sheet(isPresented: $scanning) {
            RemoteGroupInviteScanner { invitation in
                scanning = false
                service.pendingInvitation = invitation
            }
        }
    }

    private func invite() {
        do {
            shown = try service.makeInvitation()
            note = nil
        } catch {
            note = RemoteDeviceGroupCopy.inviteUnavailable
        }
    }

    private func paste() {
        guard let text = UIPasteboard.general.string, let invitation = RemoteGroupInvitation(scanned: text) else {
            note = RemoteDeviceGroupCopy.invalidInvite
            return
        }
        note = nil
        service.pendingInvitation = invitation
    }
}

/// 出示的邀请：二维码、分享 / 拷贝链接、有效期；没有默认中继时说一句只能在同一局域网里用。
struct RemoteGroupInviteCodeSheet: View {
    let invitation: RemoteGroupInvitation
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let image = Self.qrImage(invitation.url.absoluteString) {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 220, height: 220)
                            .padding(16)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .accessibilityLabel(Text(RemoteDeviceGroupCopy.inviteTitle))
                    }
                    Text(RemoteDeviceGroupCopy.inviteCaption(minutes: Int(RemoteGroupInvitation.lifetime / 60)))
                        .font(M.sans(14)).foregroundStyle(M.text2)
                        .multilineTextAlignment(.center)
                    if invitation.relay == nil {
                        Text(RemoteDeviceGroupCopy.inviteLANOnly)
                            .font(M.sans(13)).foregroundStyle(M.text3)
                            .multilineTextAlignment(.center)
                    }
                    VStack(spacing: 10) {
                        ShareLink(item: invitation.url) {
                            Label(String(localized: "分享链接"), systemImage: "square.and.arrow.up")
                                .font(M.sans(16, weight: .semibold))
                                .frame(maxWidth: .infinity, minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(M.accent)
                        MBtn(title: copied ? RemoteDeviceGroupCopy.linkCopied : RemoteDeviceGroupCopy.copyLink,
                             kind: .secondary, full: true) {
                            UIPasteboard.general.url = invitation.url
                            copied = true
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: M.readableWidth)
                .frame(maxWidth: .infinity)
            }
            .background(M.canvas)
            .navigationTitle(Text(RemoteDeviceGroupCopy.inviteTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// 扫别的设备出示的邀请二维码。不是入组邀请的码提示一句继续扫。
struct RemoteGroupInviteScanner: View {
    let onScanned: (RemoteGroupInvitation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var access: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var note: String?

    var body: some View {
        NavigationStack {
            Group {
                if access == .authorized {
                    ZStack(alignment: .bottom) {
                        QRCodeCamera { text in
                            guard let invitation = RemoteGroupInvitation(scanned: text) else {
                                note = RemoteDeviceGroupCopy.invalidInvite
                                return false
                            }
                            onScanned(invitation)
                            return true
                        }
                        .ignoresSafeArea()
                        Text(note ?? RemoteDeviceGroupCopy.scanInviteHint)
                            .font(M.sans(14, weight: .medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background { Capsule().fill(.black.opacity(0.6)) }
                            .padding(.bottom, 40).padding(.horizontal, 24)
                    }
                } else if access == .notDetermined {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("uTerm 没有相机权限。前往「设置」允许 uTerm 访问相机。")
                        .font(M.sans(15)).foregroundStyle(M.text2)
                        .multilineTextAlignment(.center)
                        .padding(24)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(Text(RemoteDeviceGroupCopy.scanInviteTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .task {
            if access == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                access = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }
}

/// 根视图上：打开 `uterm://join` 链接、扫到或粘贴了邀请（`service.pendingInvitation`）时确认要不要加入；确认后弹一张单子显示
/// 验证码与进度，不管你在哪一页。
struct RemoteGroupInviteLinkHandler: ViewModifier {
    @Environment(RemoteDeviceGroupService.self) private var service
    @State private var failure: String?
    @State private var showsProgress = false

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                guard let invitation = RemoteGroupInvitation(scanned: url.absoluteString) else { return }
                service.pendingInvitation = invitation
            }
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
                Button("好", role: .cancel) { failure = nil }
            } message: {
                Text(failure ?? "")
            }
            .sheet(isPresented: $showsProgress) {
                RemoteGroupInviteProgressSheet()
                    .presentationDetents([.medium])
                    .presentationBackground(M.canvas)
            }
    }

    private func accept(_ invitation: RemoteGroupInvitation) {
        do {
            try service.acceptInvitation(invitation)
            showsProgress = true
        } catch {
            failure = RemoteDeviceGroupCopy.invitationError(error, inviter: invitation.inviter.name)
        }
    }
}

/// 凭邀请加入的进度：显示验证码（在邀请人那台上输入）、失败原因，或「已加入」。
struct RemoteGroupInviteProgressSheet: View {
    @Environment(RemoteDeviceGroupService.self) private var service
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            if let model = service.model {
                switch model.joinState {
                case .showingCode(let code, _):
                    Text(RemoteDeviceGroupCopy.codeTitle)
                        .font(M.sans(17, weight: .bold)).foregroundStyle(M.text)
                        .multilineTextAlignment(.center)
                    Text(RemotePairingCode.grouped(code))
                        .font(.system(size: 40, weight: .semibold, design: .monospaced))
                        .foregroundStyle(M.text)
                        .textSelection(.enabled)
                    if let invitation = model.invitation {
                        Text(RemoteDeviceGroupCopy.joiningVia(invitation))
                            .font(M.sans(13)).foregroundStyle(M.text3)
                            .multilineTextAlignment(.center)
                    }
                    MBtn(title: String(localized: "取消"), kind: .secondary, full: true) {
                        model.cancelJoin()
                        dismiss()
                    }
                case .failed(let reason):
                    Text(RemoteDeviceGroupCopy.failedTitle)
                        .font(M.sans(17, weight: .bold)).foregroundStyle(M.text)
                    Text(reason)
                        .font(M.sans(13)).foregroundStyle(M.text3)
                        .multilineTextAlignment(.center)
                    MBtn(title: String(localized: "好"), kind: .secondary, full: true) {
                        model.cancelJoin()
                        dismiss()
                    }
                case .joined, nil:
                    MIcon(name: "check", size: 28, color: M.success)
                    Text(model.awaitingAcknowledgement.map(RemoteDeviceGroupCopy.awaiting) ?? String(localized: "已加入设备组。"))
                        .font(M.sans(15)).foregroundStyle(M.text)
                        .multilineTextAlignment(.center)
                    MBtn(title: String(localized: "完成"), kind: .primary, full: true) { dismiss() }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: M.readableWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await service.keepActive() }
    }
}
