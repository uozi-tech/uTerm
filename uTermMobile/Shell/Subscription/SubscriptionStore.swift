import Foundation
import Observation
import StoreKit

/// iOS 版的订阅（uTerm Pro，月付 / 年付，都不带商店的免费试用）。StoreKit 2：本机读权益、监听交易更新。
/// 另有一个只发兑换码、不在 App 里卖的买断商品（永久版，非消耗型），拿到它等于永久订阅。
///
/// 规则：全部功能都在订阅里，门开在「开始用」的那一下（连主机、开文件、远控 Mac、跑快捷命令，见
/// `MobileStore` 里的 `admits`）。没订阅也能看主机列表（iCloud 同步来的）、改设置、用体验主机。
/// 权益还没读出来（冷启动那几毫秒）时不拦，免得刚打开就误弹订阅页。
///
/// 首次启动起有一段免费体验（`FreeTrial`，App 自己计时）：这段时间门禁放行、不弹订阅页，订阅页仍然随时能从
/// 设置里打开。体验期只影响 `isEntitled`，不算订阅：`isSubscribed` 和「买成功后接着做」都不看它。
///
/// Mac 官网版是 Developer ID 分发，用不了 App Store 订阅，所以这套只在 iOS。
@MainActor
@Observable
final class SubscriptionStore {
    enum Status: Equatable {
        /// 还没读出来。
        case unknown
        case active(productID: String, expires: Date?)
        case inactive
    }

    /// 商品 ID 跟着 bundle id 走（外部贡献者换了前缀也能用自己的 App Store Connect 记录测）。
    nonisolated static var productPrefix: String { (Bundle.main.bundleIdentifier ?? "com.uozi.uTerm") + ".pro" }
    nonisolated static var yearlyID: String { productPrefix + ".yearly" }
    nonisolated static var monthlyID: String { productPrefix + ".monthly" }
    /// 订阅页里卖的两档。
    nonisolated static var productIDs: [String] { [yearlyID, monthlyID] }
    /// 永久版：只经兑换码（App Store 的 offer code）发放，订阅页不卖。
    nonisolated static var lifetimeID: String { productPrefix + ".lifetime" }
    /// 算作 uTerm Pro 的全部商品。
    nonisolated static var entitlementIDs: [String] { productIDs + [lifetimeID] }

    /// 界面要分清的几种情形。订阅了的人看不到体验期。
    enum Access: Equatable {
        /// 权益还没读出来。
        case unknown
        case subscribed
        case trial(daysLeft: Int)
        case trialEnded
        /// 没订阅，也没有可说的体验期（没接体验期，或者这次判定不出来）。
        case unsubscribed
    }

    private(set) var status: Status = .unknown
    /// 免费体验期的判定结果。nil = 没接体验期，或者还没判定。
    private(set) var trial: FreeTrial.State?
    /// 订阅页是否在显示（根视图据此弹 sheet）。
    var paywallPresented = false
    /// 门禁拦下一个操作时换一个新值：根视图稍等片刻再弹订阅页。拦下的操作常常来自正在收起的
    /// 命令面板 / 面板，同一帧里再弹一层会被 SwiftUI 丢掉。
    private(set) var paywallRequest: UUID?

    /// 订阅页里一次购买走到哪了。点下订阅按钮到系统的付款面板弹出来要好几秒（沙盒更久），
    /// 付完到权益读出来也要一会儿，订阅页据此盖一层「正在…」，免得看着像卡住、又去点第二下。
    enum PurchasePhase: Equatable {
        case idle
        /// 已经点了订阅，等 App Store 的付款面板 / 用户付款。
        case purchasing
        /// 付款成功，正在确认权益。
        case confirming
    }

    private(set) var purchasePhase: PurchasePhase = .idle

    /// 订阅页因为哪个操作弹出来：买成功就接着做，关掉没买就丢掉。
    @ObservationIgnored private var pendingAction: (() -> Void)?
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var resolvedWaiters: [CheckedContinuation<Void, Never>] = []
    /// 固定状态（测试宿主、调试开关）：不碰 StoreKit。
    @ObservationIgnored private let fixed: Status?
    /// 判定免费体验期（读钥匙串，在主线程之外调）。nil = 没有体验期。
    @ObservationIgnored private let evaluateTrial: (@Sendable () -> FreeTrial.State)?
    @ObservationIgnored private var started = false

    init(fixed: Status? = nil, trial: (@Sendable () -> FreeTrial.State)? = nil) {
        self.fixed = fixed
        evaluateTrial = trial
        if let fixed { status = fixed }
    }

    /// App 用的那一份：测试宿主里视为已订阅、没有体验期（现有用例不受门禁影响，也不往钥匙串里记东西）；
    /// Debug 构建认启动参数 `-UTermSubscriptionOverride active|inactive` 与 `-UTermTrialOverride active|ended|<剩余天数>`。
    static func live() -> SubscriptionStore {
        if TestHostEnvironment.isActive { return SubscriptionStore(fixed: .active(productID: "test-host", expires: nil)) }
        let trial = liveTrial()
        #if DEBUG
        switch UserDefaults.standard.string(forKey: DefaultsKey.subscriptionOverride)?.lowercased() {
        case "active": return SubscriptionStore(fixed: .active(productID: "debug", expires: nil), trial: trial)
        case "inactive": return SubscriptionStore(fixed: .inactive, trial: trial)
        default: break
        }
        #endif
        return SubscriptionStore(trial: trial)
    }

    private static func liveTrial() -> @Sendable () -> FreeTrial.State {
        #if DEBUG
        if let state = FreeTrial.State(override: UserDefaults.standard.string(forKey: DefaultsKey.freeTrialOverride)) {
            return { state }
        }
        #endif
        let tracker = FreeTrialTracker.live()
        return { tracker.evaluate() }
    }

    /// 能不能直接用（订阅中、免费体验中，或者还没读出来）。
    var isEntitled: Bool { status != .inactive || (trial?.allowsUse ?? false) }

    var access: Access {
        switch status {
        case .unknown: return .unknown
        case .active: return .subscribed
        case .inactive:
            switch trial {
            case .active(let daysLeft): return .trial(daysLeft: daysLeft)
            case .ended: return .trialEnded
            case .undetermined, nil: return .unsubscribed
            }
        }
    }

    var isSubscribed: Bool { if case .active = status { return true } else { return false } }

    /// 永久版（兑换码拿到的）：没有续期、不用管理订阅。
    var isLifetime: Bool { if case .active(Self.lifetimeID, _) = status { return true } else { return false } }

    /// 启动时调一次：读当前权益，之后跟着交易更新（续订、退款、别的设备买的）走。
    func start() {
        guard !started else { return }
        started = true
        if fixed == nil {
            updatesTask = Task { [weak self] in
                for await update in Transaction.updates {
                    if case .verified(let transaction) = update { await transaction.finish() }
                    await self?.refresh()
                }
            }
        }
        Task { await refresh() }
    }

    /// 重新读一遍权益（回前台、买完、恢复购买之后）。过期不会产生交易，所以回前台要读。
    /// 免费体验期也在这里重新判定，而且排在权益之前：权益读出来时已经知道还在不在体验期。
    func refresh() async {
        if let evaluateTrial {
            // 要读钥匙串，不占主线程。
            trial = await Task.detached { evaluateTrial() }.value
            resumeWaitersIfResolved()
        }
        guard fixed == nil else { return }
        var best: (id: String, expires: Date?)?
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement,
                  Self.entitlementIDs.contains(transaction.productID),
                  transaction.revocationDate == nil else { continue }
            if let expires = transaction.expirationDate, expires < Date() { continue }
            // 没有到期日（永久版）算最晚，同时有订阅和永久版时取永久版。
            if best.map({ (transaction.expirationDate ?? .distantFuture) > ($0.expires ?? .distantFuture) }) ?? true {
                best = (transaction.productID, transaction.expirationDate)
            }
        }
        apply(best.map { .active(productID: $0.id, expires: $0.expires) } ?? .inactive)
    }

    /// 测试用：直接给一个状态（等同读到了这样的权益）。
    func apply(_ newStatus: Status) {
        status = newStatus
        resumeWaitersIfResolved()
        if isSubscribed, let action = pendingAction {
            pendingAction = nil
            paywallPresented = false
            action()
        }
    }

    /// 权益和体验期都判定出来了。
    private var isResolved: Bool { status != .unknown && (evaluateTrial == nil || trial != nil) }

    private func resumeWaitersIfResolved() {
        guard isResolved else { return }
        let waiters = resolvedWaiters
        resolvedWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// 等到权益和体验期都判定出来（启动时恢复上次的标签要先知道能不能连）。
    func waitUntilResolved() async {
        guard !isResolved else { return }
        await withCheckedContinuation { resolvedWaiters.append($0) }
    }

    /// 门禁：订阅中、免费体验中（或还没读出来）就直接做；否则弹订阅页，买成功后接着做。返回是否已经放行。
    @discardableResult
    func require(_ action: @escaping () -> Void) -> Bool {
        if isEntitled {
            action()
            return true
        }
        pendingAction = action
        paywallRequest = UUID()
        return false
    }

    /// 订阅页关掉了：没买就不再接着做刚才的操作。
    func paywallDismissed() {
        pendingAction = nil
        paywallRequest = nil
        purchasePhase = .idle
    }

    /// 订阅页里点了订阅按钮（`onInAppPurchaseStart`）。
    func purchaseStarted() {
        purchasePhase = .purchasing
    }

    /// 订阅页里的购买结束（`onInAppPurchaseCompletion`）：取消、出错、等家长批准都回到空闲；
    /// 买成功先确认权益，读完再回到空闲（订阅上了订阅页会自己关掉）。
    func purchaseCompleted(_ result: Result<Product.PurchaseResult, Error>) async {
        guard case .success(let purchase) = result, case .success = purchase else {
            purchasePhase = .idle
            return
        }
        purchasePhase = .confirming
        await handlePurchase(purchase)
        purchasePhase = .idle
    }

    /// 订阅页里的购买完成。
    func handlePurchase(_ result: Product.PurchaseResult) async {
        if case .success(let verification) = result, case .verified(let transaction) = verification {
            await transaction.finish()
        }
        await refresh()
    }

    /// 恢复购买：向 App Store 同步一遍再读。
    func restore() async {
        try? await AppStore.sync()
        await refresh()
    }
}
