import AppKit
import SwiftUI
import UDesignKit

/// 把一个 `HostKeyChallengeRelay` 接成主机密钥征询的单子。放进页面里（看不见、不占位置），页面在窗口里时就会弹。
final class HostKeySheetPresenter: SettingsSectionView {
    private let relay: HostKeyChallengeRelay
    private weak var sheet: HostKeyPromptSheet?
    private var isPresenting = false

    init(relay: HostKeyChallengeRelay) {
        self.relay = relay
        super.init()
        observe(distinct: { relay.pendingChallenge?.id }, apply: { [weak self] _ in self?.sync() })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let isPresenting = window != nil
        if isPresenting != self.isPresenting {
            self.isPresenting = isPresenting
            isPresenting ? relay.presenterAppeared() : relay.presenterDisappeared()
        }
        sync()
    }

    private func sync() {
        let challenge = window == nil ? nil : relay.pendingChallenge
        guard challenge?.id != sheet?.challenge.id else { return }
        sheet?.dismiss()
        guard let challenge else { return }
        let sheet = HostKeyPromptSheet(challenge: challenge) { [relay] in relay.resolve($0, for: challenge.id, byUser: true) }
        // 不是按钮关的（切走标签、关窗口）：按「没人回答」结束这一问，不当成用户拒绝。答过的那一问已经不在队首，不受影响。
        sheet.onDismiss = { [weak self, relay] in
            relay.dismiss(challenge.id)
            self?.sheet = nil
            self?.sync()
        }
        self.sheet = sheet
        sheet.present(on: window)
    }
}

/// 主机密钥征询。未知主机用中性样式；密钥不匹配用红色醒目警告；连接方式变弱了（`.weakAlgorithms`）
/// 用警示色，「取消」是默认按钮（回车），「仍然连接」要点。
final class HostKeyPromptSheet: SheetPage {
    let challenge: HostKeyChallenge

    /// - Parameter decide: true = 信任并继续；false = 取消。
    init(challenge: HostKeyChallenge, decide: @escaping (Bool) -> Void) {
        self.challenge = challenge
        super.init(width: 460)
        let endpoint = "\(challenge.host):\(String(challenge.port))"
        var rows: [NSView]
        switch challenge.kind {
        case .unknown:
            rows = [Self.heading("lock.shield", String(localized: "首次连接到此主机"), UDNSColor.text),
                    UDLabel(String(localized: "\(endpoint) 的主机密钥尚未被信任。"), color: UDNSColor.text2, yieldsWidth: true),
                    Self.fingerprint(String(localized: "密钥指纹"), challenge.newFingerprint)]
        case .mismatch:
            rows = [Self.heading("exclamationmark.triangle.fill", String(localized: "主机密钥已变化"), UDNSColor.danger),
                    UDLabel(String(localized: "\(endpoint) 出示的主机密钥与已信任的不同。这可能是主机重装过系统，也可能是中间人攻击。"), color: UDNSColor.danger, yieldsWidth: true)]
            if let old = challenge.oldFingerprint { rows.append(Self.fingerprint(String(localized: "已信任", comment: "主机密钥指纹：此前已信任的那一份"), old)) }
            rows.append(Self.fingerprint(String(localized: "本次出示", comment: "主机密钥指纹：这次连接主机出示的那一份"), challenge.newFingerprint))
        case .weakAlgorithms:
            rows = [Self.heading("exclamationmark.triangle.fill", WeakAlgorithmsCopy.title(challenge), UDNSColor.caution),
                    UDLabel(WeakAlgorithmsCopy.summary(challenge), yieldsWidth: true), UDLabel(WeakAlgorithmsCopy.advice(challenge), color: UDNSColor.text2, yieldsWidth: true)]
        }
        func answer(_ isTrusted: Bool) -> () -> Void {
            { [weak self] in
                decide(isTrusted)
                self?.dismiss()
            }
        }
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, onPress: answer(false))
        cancel.keyEquivalent = "\u{1b}"
        if challenge.isWeakAlgorithms {
            // 取消是安全的那一边：回车也是它。
            let safe = UDButtonView(String(localized: "取消"), onPress: answer(false))
            safe.keyEquivalent = "\r"
            rows.append(Self.buttons([UDButtonView(String(localized: "仍然连接", comment: "连接方式变弱时照样连接"), style: .secondary, onPress: answer(true)), safe]))
        } else {
            let trust = UDButtonView(challenge.kind == .unknown ? String(localized: "信任并连接") : String(localized: "我了解风险，信任新密钥"),
                                     style: challenge.kind == .mismatch ? .danger : .primary, onPress: answer(true))
            rows.append(Self.buttons([cancel, trust]))
        }
        setContent(rows)
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    private static func heading(_ symbol: String, _ text: String, _ color: NSColor) -> NSView {
        let label = UDLabel(text, style: .section, color: color, yieldsWidth: true)
        label.markAsHeading()
        return UDDialogStack.row([UDSymbolView(symbol, size: 15, color: color), label], spacing: 8)
    }

    private static func fingerprint(_ caption: String, _ value: String) -> NSView {
        let label = UDLabel(value, style: .code, yieldsWidth: true)
        label.isSelectable = true
        return UDDialogStack.group([UDLabel(caption, style: .label, color: UDNSColor.text3, lines: 1), label], spacing: 2)
    }
}

extension View {
    /// 还是 SwiftUI 的窗口外壳里用。
    func hostKeySheet(_ relay: HostKeyChallengeRelay) -> some View {
        background { AppKitHost { HostKeySheetPresenter(relay: relay) }.id(ObjectIdentifier(relay)) }
    }
}
