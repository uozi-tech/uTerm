import StoreKit
import SwiftUI

/// 设置 › 订阅：当前状态、订阅 / 管理订阅、兑换码、恢复购买。
struct SettingsSubscriptionSection: View {
    /// App 注入；测试里单独渲染设置页时可能没有，那就不显示这一组。
    @Environment(SubscriptionStore.self) private var subscriptions: SubscriptionStore?

    var body: some View {
        if let subscriptions { SubscriptionSettingsGroup(subscriptions: subscriptions) }
    }
}

private struct SubscriptionSettingsGroup: View {
    let subscriptions: SubscriptionStore
    @State private var managing = false
    @State private var restoring = false
    @State private var redeeming = false

    var body: some View {
        MInsetGroup(header: String(localized: "订阅"), footer: footer) {
            MInsetRow(icon: "spark", label: "uTerm Pro", value: statusText)
            if subscriptions.isLifetime {
                EmptyView()
            } else if subscriptions.isSubscribed {
                MInsetRow(icon: "gear", label: String(localized: "管理订阅"), chevron: true,
                          onTap: { managing = true })
            } else {
                MInsetRow(icon: "spark", label: String(localized: "订阅 uTerm Pro"), chevron: true,
                          onTap: { subscriptions.paywallPresented = true })
            }
            MInsetRow(icon: "gift", label: String(localized: "兑换码"), chevron: true,
                      onTap: { redeeming = true })
            MInsetRow(icon: "refresh", label: restoring ? String(localized: "正在恢复…") : String(localized: "恢复购买"),
                      last: true, onTap: restore)
        }
        .manageSubscriptionsSheet(isPresented: $managing)
        // App Store 自带的兑换页：订阅的优惠码和永久版的兑换码都在这里输。兑换成功会走 Transaction.updates，
        // 这里再读一遍是为了关掉兑换页时状态立刻跟上。
        .offerCodeRedemption(isPresented: $redeeming) { _ in
            Task { await subscriptions.refresh() }
        }
    }

    private var statusText: String {
        switch subscriptions.status {
        case .unknown: return String(localized: "正在读取…")
        case .inactive:
            switch subscriptions.access {
            case .trial(let daysLeft): return String(localized: "免费体验 · 还剩 \(daysLeft) 天")
            case .trialEnded: return String(localized: "免费体验已结束")
            default: return String(localized: "未订阅")
            }
        case .active(SubscriptionStore.lifetimeID, _): return String(localized: "永久版")
        case .active(_, let expires?):
            return String(localized: "订阅中，\(expires.formatted(date: .abbreviated, time: .omitted)) 续期")
        case .active: return String(localized: "订阅中")
        }
    }

    /// 订阅了的人只看到续期说明（永久版什么都不用说）；其余按有没有体验期分两种写法。
    private var footer: String? {
        switch subscriptions.access {
        case .subscribed:
            return subscriptions.isLifetime ? nil : String(localized: "订阅按 App Store 的规则自动续期，可随时在「管理订阅」中取消。")
        case .trial, .trialEnded:
            return String(localized: "免费体验结束后，需订阅 uTerm Pro 才能连接主机，届时不会自动扣费；「体验主机」始终可用。订阅按 App Store 的规则自动续期，可随时取消。")
        case .unknown, .unsubscribed:
            return String(localized: "连接主机需订阅 uTerm Pro；「体验主机」始终可用。订阅按 App Store 的规则自动续期，可随时取消。")
        }
    }

    private func restore() {
        guard !restoring else { return }
        restoring = true
        Task {
            await subscriptions.restore()
            restoring = false
        }
    }
}
