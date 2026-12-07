import StoreKit
import StoreKitTest
import XCTest
@testable import uTermMobile

/// 订阅门禁：「开始用」的入口没订阅时弹订阅页，买成功后接着做；体验主机不受限。
@MainActor
final class SubscriptionGateTests: XCTestCase {
    private func makeHost(_ name: String = "web") -> ServerProfile {
        let host = ServerProfile()
        host.name = name
        host.host = "example.com"
        return host
    }

    func testInactiveBlocksConnectAndShowsPaywall() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        store.requestConnect(makeHost(), kind: .terminal)
        XCTAssertNil(store.openTarget)
        XCTAssertNotNil(subscriptions.paywallRequest)
    }

    func testPurchaseRunsTheBlockedAction() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        let host = makeHost()
        store.requestConnect(host, kind: .sftp)
        XCTAssertNil(store.openTarget)
        subscriptions.apply(.active(productID: SubscriptionStore.yearlyID, expires: nil))
        XCTAssertEqual(store.openTarget?.kind, .sftp)
        XCTAssertTrue(store.showWorkspace)
    }

    func testDismissingPaywallDropsTheBlockedAction() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        store.requestConnect(makeHost(), kind: .terminal)
        subscriptions.paywallDismissed()
        subscriptions.apply(.active(productID: SubscriptionStore.monthlyID, expires: nil))
        XCTAssertNil(store.openTarget)
    }

    func testActiveAndUnknownAllow() {
        for status: SubscriptionStore.Status in [.active(productID: "x", expires: nil), .unknown] {
            let subscriptions = SubscriptionStore(fixed: status)
            let store = MobileStore()
            store.subscription = subscriptions
            store.requestConnect(makeHost(), kind: .terminal)
            XCTAssertNotNil(store.openTarget, "\(status)")
            XCTAssertNil(subscriptions.paywallRequest)
        }
    }

    /// 点了订阅到付款面板弹出来要好几秒：这段时间订阅页要显示在等，取消 / 出错 / 等批准后回到空闲。
    func testPurchasePhaseCoversTheWaitAndResetsWhenNotBought() async {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        XCTAssertEqual(subscriptions.purchasePhase, .idle)
        let outcomes: [Result<Product.PurchaseResult, Error>] = [
            .success(.userCancelled), .success(.pending), .failure(StoreKitError.networkError(URLError(.notConnectedToInternet))),
        ]
        for outcome in outcomes {
            subscriptions.purchaseStarted()
            XCTAssertEqual(subscriptions.purchasePhase, .purchasing)
            await subscriptions.purchaseCompleted(outcome)
            XCTAssertEqual(subscriptions.purchasePhase, .idle, "\(outcome)")
        }
    }

    func testDismissingPaywallClearsPurchasePhase() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        subscriptions.purchaseStarted()
        subscriptions.paywallDismissed()
        XCTAssertEqual(subscriptions.purchasePhase, .idle)
    }

    func testDemoHostIsNotGated() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        store.openDemo(.terminal)
        XCTAssertEqual(store.demoRequest?.kind, .terminal)
        XCTAssertTrue(store.showWorkspace)
        XCTAssertNil(subscriptions.paywallRequest)
    }

    func testDemoTabHasNoAgent() {
        let term = TermTab(host: DemoHostProfile.shared, transportFactory: .demo)
        XCTAssertTrue(term.isDemo)
        XCTAssertFalse(term.offersAgent)
        XCTAssertTrue(TermTab(host: makeHost()).offersAgent)
    }

    func testQuickCommandRunIsGated() {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        let host = makeHost()
        let command = QuickCommand()
        command.name = "uptime"
        command.command = "uptime"
        command.serverIDs = [host.id]
        store.runCommand(command, hosts: [host])
        XCTAssertTrue(store.parallelSessions.isEmpty)
        XCTAssertNotNil(subscriptions.paywallRequest)
    }
}

/// 真的走 StoreKit（本地配置 `Config/uTerm.storekit`，不连 App Store）：买、试用资格、过期、恢复。
@MainActor
final class SubscriptionStoreKitTests: XCTestCase {
    private var session: SKTestSession!

    override func setUp() async throws {
        try await super.setUp()
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Config/uTerm.storekit")
        session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    override func tearDown() async throws {
        session?.clearTransactions()
        try await super.tearDown()
    }

    func testProductsMatchConfiguredIDs() async throws {
        let products = try await Product.products(for: SubscriptionStore.productIDs)
        XCTAssertEqual(Set(products.map(\.id)), Set(SubscriptionStore.productIDs))
        let yearly = try XCTUnwrap(products.first { $0.id == SubscriptionStore.yearlyID })
        XCTAssertEqual(yearly.subscription?.introductoryOffer?.paymentMode, .freeTrial)
        let eligible = await yearly.subscription?.isEligibleForIntroOffer
        XCTAssertEqual(eligible, true)
    }

    func testNoPurchaseIsInactive() async {
        let store = SubscriptionStore()
        await store.refresh()
        XCTAssertEqual(store.status, .inactive)
    }

    func testPurchaseMakesActive() async throws {
        let store = SubscriptionStore()
        _ = try await session.buyProduct(identifier: SubscriptionStore.monthlyID)
        await store.refresh()
        guard case .active(let id, let expires) = store.status else { return XCTFail("应在订阅中：\(store.status)") }
        XCTAssertEqual(id, SubscriptionStore.monthlyID)
        XCTAssertNotNil(expires)
    }

    /// 永久版（兑换码发的买断商品）算作 uTerm Pro，没有到期日；和订阅同时在时以永久版为准。
    func testLifetimeUnlocksWithoutExpiry() async throws {
        let products = try await Product.products(for: [SubscriptionStore.lifetimeID])
        XCTAssertEqual(products.first?.type, .nonConsumable)
        let store = SubscriptionStore()
        _ = try await session.buyProduct(identifier: SubscriptionStore.monthlyID)
        _ = try await session.buyProduct(identifier: SubscriptionStore.lifetimeID)
        await store.refresh()
        XCTAssertEqual(store.status, .active(productID: SubscriptionStore.lifetimeID, expires: nil))
        XCTAssertTrue(store.isLifetime)
        XCTAssertTrue(store.isEntitled)
    }

    /// 订阅页里买成功：先「确认中」，权益读出来后回到空闲、状态变成订阅中。
    func testPurchaseCompletionConfirmsThenGoesIdle() async throws {
        let store = SubscriptionStore()
        store.purchaseStarted()
        // `Product.purchase()` 在测试宿主里等不到付款面板会一直挂着，用测试会话买，再包成订阅页拿到的结果。
        let transaction = try await session.buyProduct(identifier: SubscriptionStore.monthlyID)
        await store.purchaseCompleted(.success(.success(.verified(transaction))))
        XCTAssertEqual(store.purchasePhase, .idle)
        XCTAssertTrue(store.isSubscribed, "\(store.status)")
    }

    func testRefundRevokes() async throws {
        let store = SubscriptionStore()
        let transaction = try await session.buyProduct(identifier: SubscriptionStore.yearlyID)
        try session.refundTransaction(identifier: UInt(transaction.id))
        await store.refresh()
        XCTAssertEqual(store.status, .inactive)
    }
}
