import StoreKit
import SwiftUI

/// 订阅页。价格、试用、自动续期说明、恢复购买、条款与隐私政策链接都用系统的 `SubscriptionStoreView`
/// 画（满足审核指南 3.1.2 对订阅页的要求），这里只给上面那块介绍。
struct SubscriptionPaywall: View {
    @Environment(SubscriptionStore.self) private var subscriptions
    @Environment(\.dismiss) private var dismiss

    /// Apple 的标准 EULA（App Store Connect 里没有填自定义条款时就是它）。
    static let termsURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    static let privacyURL = URL(string: "https://github.com/uozi-tech/uTerm/blob/main/PRIVACY.md")!

    var body: some View {
        SubscriptionStoreView(productIDs: SubscriptionStore.productIDs) {
            SubscriptionPaywallHeader(trialEnded: subscriptions.access == .trialEnded)
        }
        .subscriptionStoreControlStyle(.prominentPicker)
        .subscriptionStoreButtonLabel(.multiline)
        .storeButton(.visible, for: .restorePurchases)
        .storeButton(.visible, for: .cancellation)
        .storeButton(.visible, for: .redeemCode)
        .subscriptionStorePolicyDestination(url: Self.termsURL, for: .termsOfService)
        .subscriptionStorePolicyDestination(url: Self.privacyURL, for: .privacyPolicy)
        .onInAppPurchaseStart { _ in subscriptions.purchaseStarted() }
        .onInAppPurchaseCompletion { _, result in await subscriptions.purchaseCompleted(result) }
        // 系统拿它铺「订阅」按钮的实心底，上面是白字。
        .tint(M.accent)
        .overlay { SubscriptionPurchaseProgress(phase: subscriptions.purchasePhase) }
        .animation(.easeOut(duration: 0.15), value: subscriptions.purchasePhase)
        .interactiveDismissDisabled(subscriptions.purchasePhase != .idle)
        .onChange(of: subscriptions.isSubscribed) { _, subscribed in
            if subscribed { dismiss() }
        }
    }
}

/// 购买进行中盖在订阅页上的一层：说明在等什么，同时挡住第二次点击。系统的付款面板弹在它上面。
struct SubscriptionPurchaseProgress: View {
    let phase: SubscriptionStore.PurchasePhase

    var body: some View {
        if let message {
            ZStack {
                Color.black.opacity(0.18).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(M.accentInk)
                    Text(message).font(M.sans(15, weight: .medium)).foregroundStyle(M.text)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .transition(.opacity)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private var message: String? {
        switch phase {
        case .idle: return nil
        case .purchasing: return String(localized: "正在连接 App Store…")
        case .confirming: return String(localized: "正在确认订阅…")
        }
    }
}

/// 订阅页顶部：一句话说清楚订阅包含什么。
struct SubscriptionPaywallHeader: View {
    /// 免费体验期刚用完的人：副标题先交代为什么到了这一页。
    var trialEnded = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(M.accent, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            VStack(spacing: 6) {
                Text("uTerm Pro").font(M.sans(26, weight: .bold)).foregroundStyle(M.text)
                subtitle
                    .font(M.sans(15)).foregroundStyle(M.text2)
                    .multilineTextAlignment(.center)
            }
            VStack(alignment: .leading, spacing: 10) {
                feature("terminal", "SSH 终端与 SFTP 文件，断网、切后台也不掉线")
                feature("display", "远程控制你的 Mac：终端、屏幕与文件")
                feature("sparkles", "终端里的 AI 助手，用你自己的模型服务")
                feature("bolt", "快捷命令一键发到多台主机并行执行")
                feature("icloud", "主机、密钥和设置经 iCloud 在设备间同步")
            }
            .padding(.horizontal, 8)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
    }

    private var subtitle: Text {
        trialEnded ? Text("免费体验已结束，订阅后可继续使用全部功能。") : Text("订阅后可以使用 uTerm 的全部功能。")
    }

    private func feature(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(M.accentInk).frame(width: 22)
            Text(text).font(M.sans(14.5)).foregroundStyle(M.text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// 根视图挂一次：门禁拦下操作时在最上层弹订阅页。
    func mobileSubscriptionPaywall(_ subscriptions: SubscriptionStore) -> some View {
        modifier(SubscriptionPaywallPresenter(subscriptions: subscriptions))
    }
}

private struct SubscriptionPaywallPresenter: ViewModifier {
    @Bindable var subscriptions: SubscriptionStore
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $subscriptions.paywallPresented, onDismiss: subscriptions.paywallDismissed) {
                SubscriptionPaywall().environment(subscriptions)
            }
            .task(id: subscriptions.paywallRequest) {
                guard subscriptions.paywallRequest != nil else { return }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, !subscriptions.isEntitled else { return }
                subscriptions.paywallPresented = true
            }
            // 订阅可能在 App 不在前台时到期 / 续上（到期不产生交易），回前台读一遍；免费体验期也在这里重新判定。
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await subscriptions.refresh() } }
            }
    }
}
