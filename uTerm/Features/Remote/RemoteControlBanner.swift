import SwiftUI
import UDesignKit
import UPaneGroups

/// 终端窗格的内容：有设备接管时，窗格顶上多一条接管状态条。
///
/// 状态条占窗格自己的高度、不盖在终端上：接管期间终端钉在手机的行列数，
/// 能显示多少就显示多少，浮层只会再挡掉一块本来就可能显示不全的内容。
struct RemoteControlledTerminal: View {
    let session: TerminalSession
    /// 分屏时只有活动组的前台标签算活动。没有这个门的宿主只挂活动标签，挂着就是活动。
    @Environment(\.activePaneGate) private var activePaneGate

    private var terminalHost: some View {
        GhosttyHostView(session: session, isActive: activePaneGate?.isActive ?? true)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let controller = session.remoteController {
                RemoteControlBanner(deviceName: controller, deviceSymbol: session.remoteControllerSymbol) {
                    session.remoteDisconnect?()
                }
            }
            terminalHost
                .overlay(alignment: .topTrailing) {
                    VStack(alignment: .trailing, spacing: 0) {
                        TerminalFindBarSlot(session: session)
                        if let offer = session.trueColorOffer {
                            TrueColorOfferBanner(session: session, offer: offer)
                        }
                    }
                }
        }
    }
}

/// 「正在被接管」状态条：说明终端为什么按别的尺寸显示，并能就地断开。
struct RemoteControlBanner: View {
    let deviceName: String
    /// 接管设备的图标（`RemoteDevicePlatform.symbol`）：Mac 接管画电脑，不画手机。
    let deviceSymbol: String
    let onDisconnect: () -> Void

    /// 手机有带电波的版本，别的设备没有，用设备本身的图标。
    private var symbol: String {
        deviceSymbol == "iphone" ? "iphone.radiowaves.left.and.right" : deviceSymbol
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(UD.accentInk)
            Text("\(deviceName) 正在接管")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(UD.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("断开", action: onDisconnect)
                .buttonStyle(.udPlain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(UD.accentInk)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(UD.accentSoft)
        .help("终端按 \(deviceName) 的尺寸运行，断开后恢复。")
    }
}
