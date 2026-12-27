import AppKit
import UDesignKit

/// 「连接手机」：一步到二维码。远程控制没开时顺带打开（面板上写明），然后出示一张配对邀请。
///
/// 两个入口共用：设置 › 远程控制 的第一组、欢迎窗口「我的 Mac」页。手机扫码配上之后这里换成「已配对」。
final class RemoteConnectPhoneSheet: SheetPage {
    @MainActor @Observable
    fileprivate final class State {
        /// 这次是不是由面板打开的远程控制（要告诉用户）。
        var enabledHere = false
        /// 邀请一直没出来（远控进程没起来等）。
        var failed = false
    }

    private let settings: RemoteControlSettings
    private let server: RemoteHostServer
    private let state = State()
    /// 打开面板时已经配对的设备：之后多出来的就是刚扫码配上的。
    private let knownPeers: Set<UUID>
    private var waiting: Task<Void, Never>?

    /// 等邀请出来的时间；过了就报失败，不一直转圈。
    static let invitationWait: Duration = .seconds(8)

    init(settings: RemoteControlSettings, server: RemoteHostServer) {
        self.settings = settings
        self.server = server
        knownPeers = Set(server.trustedPeers.map(\.id))
        super.init(width: 320)
        let title = Self.title(String(localized: "连接手机"))
        title.alignment = .center
        let content = SlotView(), secondary = SlotView()
        let buttons = NSStackView(views: [secondary, defaultButton(String(localized: "完成"))])
        buttons.spacing = 8
        let stack = NSStackView(views: [title, content, buttons])
        stack.orientation = .vertical
        stack.spacing = 14
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        fill(with: stack, insets: NSEdgeInsets(top: 22, left: 22, bottom: 22, right: 22))

        observe({ [state, knownPeers] in
            (server.trustedPeers.first { !knownPeers.contains($0.id) }?.displayName, server.pairingInvitation, state.failed, state.enabledHere)
        }, apply: { [weak self] pairedName, invitation, failed, enabledHere in
            content.show(Self.content(pairedName: pairedName, invitation: invitation, failed: failed, enabledHere: enabledHere))
            let text = invitation?.url.absoluteString
            secondary.show(pairedName == nil && text != nil ? UDButtonView.copy(title: String(localized: "拷贝链接")) { text ?? "" }
                : pairedName == nil && failed ? UDButtonView(String(localized: "重试"), style: .secondary) { self?.waitForInvitation() } : nil)
        })
    }

    isolated deinit { waiting?.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { waiting?.cancel() } else { waitForInvitation() }
    }

    private static func content(pairedName: String?, invitation: RemotePairingInvitation?, failed: Bool, enabledHere: Bool) -> NSView {
        if let pairedName {
            let label = UDLabel(String(localized: "已配对「\(pairedName)」"), yieldsWidth: true)
            label.alignment = .center
            let stack = NSStackView(views: [UDSymbolView("checkmark.circle.fill", size: 40, color: UDNSColor.success), label])
            stack.orientation = .vertical
            stack.spacing = 14
            return stack
        }
        if let invitation {
            return PairingQRCodeView(text: invitation.url.absoluteString, caption: RemoteConnectPhoneCopy.caption(hasRelay: invitation.relay != nil, enabledHere: enabledHere))
        }
        if failed { return UDSettingsNoteView(tone: .danger, text: String(localized: "无法生成二维码")) }
        let bar = UDIndeterminateBarView().pinned(width: 120), box = NSView().pinned(height: 224)
        bar.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(bar)
        NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: box.centerXAnchor), bar.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
        return box
    }

    private func waitForInvitation() {
        state.failed = false
        if !settings.isEnabled {
            settings.isEnabled = true
            state.enabledHere = true
        }
        waiting?.cancel()
        // 刚打开总开关时服务（或远控进程）还在起来：隔一会儿再要一次，直到邀请出来。
        waiting = Task { [server, state] in
            let deadline = ContinuousClock.now + Self.invitationWait
            while server.pairingInvitation == nil, !Task.isCancelled {
                server.showPairingInvitation()
                try? await Task.sleep(for: .milliseconds(400))
                if server.pairingInvitation == nil, ContinuousClock.now > deadline {
                    state.failed = true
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
