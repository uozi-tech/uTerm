import AppKit
import UDesignKit

/// 并行执行窗口里「主机指纹未信任」的内联提示卡 —— 展示指纹 +「信任并重试」。
///
/// 并行 / Agent 路径建连时 host-key 审批恒拒绝（无交互入口），因此首次连接的未知指纹、
/// 或指纹变更的主机会**连接失败**。此卡复用与终端 / SFTP 征询同源的 `HostKeyChallenge`
/// 把真实指纹摆给用户：确认无误后点「信任并重试」，仅重跑该台 —— 用一个会信任新密钥的
/// 执行器重建连接，握手成功即把密钥写入信任库（TOFU）。
///
/// 未知指纹用中性「警示」色（`UD.caution`）；指纹变更（可能中间人）用红色（`UD.danger`）醒目警告。
/// 信任过的主机这次只肯用 SHA-1 时代的旧算法（`.weakAlgorithms`）也用这张卡：没有指纹，按钮是「仍然连接并重试」，
/// 用警示色（降级本身未必是攻击，多半是服务器配置变了）。
final class HostKeyRetryCard: NSView {
    private let challenge: HostKeyChallenge

    init(challenge: HostKeyChallenge, onTrust: @escaping () -> Void) {
        self.challenge = challenge
        super.init(frame: .zero)
        let heading = UDDialogStack.row([UDSymbolView(icon, size: 12, color: tint),
                                         UDLabel(title, style: UDTextStyle(size: 12, line: 17, weight: .semibold), color: tint, yieldsWidth: true)], spacing: 7)
        var rows: [NSView] = [heading, UDLabel(message, style: .note, color: UDNSColor.text2, yieldsWidth: true)]
        if isMismatch, let old = challenge.oldFingerprint {
            rows.append(Self.fingerprint(String(localized: "已信任", comment: "此前已信任的主机密钥指纹"), old))
        }
        // 连接方式那一问没有指纹可核对。
        if !isWeak {
            rows.append(Self.fingerprint(isMismatch ? String(localized: "本次出示", comment: "主机这次出示的密钥指纹") : String(localized: "指纹", comment: "主机密钥指纹"),
                                         challenge.newFingerprint))
        }
        let trust = UDButtonView(buttonTitle, style: isMismatch ? .danger : .primary, height: 28, onPress: onTrust)
        rows.append(UDDialogStack.row([UDDialogStack.spacer(), trust]))
        fill(with: TintBox(UDDialogStack.group(rows, spacing: 9), tint.withAlphaComponent(0.10), radius: 9, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var isMismatch: Bool { challenge.kind == .mismatch }
    private var isWeak: Bool { challenge.isWeakAlgorithms }
    private var tint: NSColor { isMismatch ? UDNSColor.danger : UDNSColor.caution }
    private var address: String { challenge.address }

    private var icon: String {
        switch challenge.kind {
        case .unknown: "lock.shield"
        case .mismatch, .weakAlgorithms: "exclamationmark.triangle.fill"
        }
    }

    private var title: String {
        switch challenge.kind {
        case .unknown: String(localized: "主机密钥未信任")
        case .mismatch: String(localized: "主机密钥已变化")
        case .weakAlgorithms:
            challenge.isJumpHost ? String(localized: "跳板机的连接方式变弱了") : String(localized: "这台主机的连接方式变弱了")
        }
    }

    private var message: String {
        switch challenge.kind {
        case .unknown:
            String(localized: "\(challenge.host):\(String(challenge.port)) 的主机密钥尚未被信任，因此并行执行时直接拒绝了连接。")
        case .mismatch:
            String(localized: "\(challenge.host):\(String(challenge.port)) 出示的主机密钥与已信任的不一致（可能是主机重装过系统，也可能是中间人攻击）。核对指纹无误后再信任。")
        case .weakAlgorithms:
            challenge.isJumpHost
                ? String(localized: "跳板机 \(address) 以前用更安全的连接方式，这次要改用较旧、安全性较低的连接方式（SHA-1）才能连上，因此并行执行时直接拒绝了连接；放行后经这台跳板机的连接都不再询问。如果你最近没有调整过这台跳板机（比如重装系统、换了 SSH 服务），可能有人在中间拦截。")
                : String(localized: "\(address) 以前用更安全的连接方式，这次要改用较旧、安全性较低的连接方式（SHA-1）才能连上，因此并行执行时直接拒绝了连接。如果你最近没有调整过这台服务器（比如重装系统、换了 SSH 服务），可能有人在中间拦截。")
        }
    }

    private var buttonTitle: String {
        switch challenge.kind {
        case .unknown: String(localized: "信任并重试")
        case .mismatch: String(localized: "我了解风险，信任并重试")
        case .weakAlgorithms: String(localized: "仍然连接并重试")
        }
    }

    private static func fingerprint(_ title: String, _ value: String) -> NSView {
        let label = UDLabel(value, style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        label.isSelectable = true
        label.toolTip = value
        return UDDialogStack.group([UDLabel(title, style: .label, color: UDNSColor.text3), label], spacing: 2)
    }
}
