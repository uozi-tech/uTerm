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

    /// Provider 的目标和看 Mac 的屏幕一样要订阅；门禁排在本机验证与建查看器之前。
    func testProviderViewerIsGatedBeforeAnythingElseRuns() async throws {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        let store = MobileStore()
        store.subscription = subscriptions
        let target = ProviderTarget(id: "t1", kind: "ios-vm", name: "phone", group: nil, detail: nil, privilege: "control",
                                    features: ["screen", "touch"], availability: .ready)
        var prepared = 0
        let prepare: @MainActor () async -> MProviderViewerRequest? = {
            prepared += 1
            let session = ProviderDesktopSource.session(target: target, maxWidth: 1920, maxHeight: 1080,
                                                        maxFrameRate: 60) { _ in
                ProviderViewerModel(target: target, broker: IdleBroker())
            }
            return MProviderViewerRequest(target: target, session: session)
        }

        store.openProviderViewer(prepare)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(prepared, 0, "没订阅时不该先要一次本机验证")
        XCTAssertNil(store.providerViewer)
        XCTAssertNotNil(subscriptions.paywallRequest)

        subscriptions.apply(.active(productID: SubscriptionStore.yearlyID, expires: nil))
        for _ in 0..<100 where store.providerViewer == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(prepared, 1, "买成功后接着打开")
        XCTAssertEqual(store.providerViewer?.target.id, "t1")
        XCTAssertEqual(store.providerViewer?.session.isExternal, true)
        XCTAssertEqual(store.providerViewer?.session.state, .idle, "会话由全屏页出现时开，门禁与建会话这一步不开流")
        store.providerViewer?.session.stop()
    }

    func testProviderViewerThatFailsToPrepareOpensNothing() async throws {
        let store = MobileStore()
        store.subscription = SubscriptionStore(fixed: .active(productID: "x", expires: nil))
        store.openProviderViewer { nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(store.providerViewer, "本机验证没过就什么都不打开")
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

/// 不会被调到的会话请求：会话建出来但不启动。
private struct IdleBroker: ProviderSessionBroker {
    func openSession(targetID: String, channels: [ProviderChannelKind]) async throws -> ProviderSessionGrant {
        throw ProviderError.canceled
    }
    func exchangeICE(session: String, ticket: String, attempt: String, offer: String) async throws -> String {
        throw ProviderError.canceled
    }
    func renewSession(_ session: String) async throws -> ProviderSessionGrant { throw ProviderError.canceled }
    func endSession(_ session: String) async {}
    func unlock(session: String) async throws -> ProviderUnlockResult { throw ProviderError.canceled }
}

/// 真的走 StoreKit（本地配置 `Config/uTerm.storekit`，不连 App Store）：买、过期、恢复。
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
        // 两档都不带商店的推介优惠：免费体验由 App 自己计时（`FreeTrial`），不叠加。
        for product in products {
            XCTAssertNil(product.subscription?.introductoryOffer, product.id)
        }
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
