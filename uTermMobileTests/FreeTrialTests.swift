import XCTest
@testable import uTermMobile

/// 免费体验期的纯逻辑：开始、剩余天数、到期、时钟回拨、多台设备、存储读失败。
final class FreeTrialTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    /// 一台「设备」：自己的本机记录，和别的设备共用一份同步存储。
    private final class Device: @unchecked Sendable {
        var now: Date
        var local: Data?
        var syncedFails = false
        var syncedWrites = 0
        let synced: RemoteMemorySyncedStorage

        init(now: Date, synced: RemoteMemorySyncedStorage = RemoteMemorySyncedStorage()) {
            self.now = now
            self.synced = synced
        }

        var tracker: FreeTrialTracker {
            FreeTrialTracker(
                now: { self.now },
                readSynced: {
                    if self.syncedFails { throw KeychainError.unexpectedStatus(-25308) }
                    return self.synced.loadAll()
                },
                writeSynced: { data, account in
                    if self.syncedFails { throw KeychainError.unexpectedStatus(-25308) }
                    self.syncedWrites += 1
                    try self.synced.save(data, account: account)
                },
                readLocal: { self.local },
                writeLocal: { self.local = $0 })
        }

        func evaluate() -> FreeTrial.State { tracker.evaluate() }

        /// 重装：本机记录没了，钥匙串还在。
        func reinstall() { local = nil }
    }

    // MARK: - 剩余天数

    func testStateBoundaries() {
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0), .active(daysLeft: 14))
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + 1), .active(daysLeft: 14))
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + day), .active(daysLeft: 13))
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + 13 * day), .active(daysLeft: 1))
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + 14 * day - 1), .active(daysLeft: 1))
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + 14 * day), .ended)
        XCTAssertEqual(FreeTrial.state(startedAt: t0, now: t0 + 400 * day), .ended)
    }

    func testStartInTheFutureNeverGivesMoreThanTheFullLength() {
        XCTAssertEqual(FreeTrial.state(startedAt: t0 + 30 * day, now: t0), .active(daysLeft: 14))
    }

    func testOnlyEndedBlocks() {
        XCTAssertTrue(FreeTrial.State.active(daysLeft: 1).allowsUse)
        XCTAssertTrue(FreeTrial.State.undetermined.allowsUse)
        XCTAssertFalse(FreeTrial.State.ended.allowsUse)
    }

    // MARK: - 开始与到期

    func testFirstLaunchStartsAndRecordsBothPlaces() throws {
        let device = Device(now: t0)
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 14))
        XCTAssertNotNil(device.local)
        let records = device.synced.loadAll().compactMap { try? JSONDecoder().decode(FreeTrial.Record.self, from: $0) }
        XCTAssertEqual(records.map(\.startedAt), [t0])
    }

    func testLaterLaunchesCountDownAndEnd() {
        let device = Device(now: t0)
        _ = device.evaluate()
        device.now = t0 + 11 * day + 60
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 3))
        device.now = t0 + 14 * day
        XCTAssertEqual(device.evaluate(), .ended)
    }

    func testReinstallDoesNotRestart() {
        let device = Device(now: t0)
        _ = device.evaluate()
        device.reinstall()
        device.now = t0 + 10 * day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 4))
        device.reinstall()
        device.now = t0 + 20 * day
        XCTAssertEqual(device.evaluate(), .ended)
    }

    // MARK: - 时钟回拨

    func testRollingTheClockBackDoesNotExtend() {
        let device = Device(now: t0)
        _ = device.evaluate()
        device.now = t0 + 15 * day
        XCTAssertEqual(device.evaluate(), .ended)
        device.now = t0 + 2 * day
        XCTAssertEqual(device.evaluate(), .ended)
        device.now = t0 - 30 * day
        XCTAssertEqual(device.evaluate(), .ended)
    }

    func testRollbackMidTrialKeepsTheLatestSeenTime() {
        let device = Device(now: t0)
        _ = device.evaluate()
        device.now = t0 + 9 * day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 5))
        device.now = t0 + 1 * day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 5))
    }

    // MARK: - 多台设备

    func testSecondDeviceSharesTheEarliestStart() {
        let phone = Device(now: t0)
        _ = phone.evaluate()
        let pad = Device(now: t0 + 12 * day, synced: phone.synced)
        XCTAssertEqual(pad.evaluate(), .active(daysLeft: 2))
        XCTAssertEqual(phone.synced.loadAll().count, 2, "每台设备一条")
        pad.now = t0 + 14 * day
        XCTAssertEqual(pad.evaluate(), .ended)
    }

    func testEarlierRecordArrivingLaterWins() throws {
        // 两台都离线各自开始，之后钥匙串同步过来：取最早的。
        let late = Device(now: t0 + 10 * day)
        XCTAssertEqual(late.evaluate(), .active(daysLeft: 14))
        let early = FreeTrial.Record(device: "other", startedAt: t0, lastSeen: t0)
        try late.synced.save(JSONEncoder().encode(early), account: early.device)
        late.now = t0 + 10 * day + 60
        XCTAssertEqual(late.evaluate(), .active(daysLeft: 4))
    }

    func testUnreadableEntriesAreIgnored() throws {
        let device = Device(now: t0)
        _ = device.evaluate()
        try device.synced.save(Data("junk".utf8), account: "junk")
        device.now = t0 + day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 13))
    }

    // MARK: - 存储读失败

    func testSyncedFailureFallsBackToLocalRecord() {
        let device = Device(now: t0)
        _ = device.evaluate()
        device.syncedFails = true
        device.now = t0 + 5 * day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 9))
        device.now = t0 + 14 * day
        XCTAssertEqual(device.evaluate(), .ended)
    }

    func testSyncedFailureWithoutLocalRecordDoesNotStartANewTrial() {
        let device = Device(now: t0)
        _ = device.evaluate()
        // 用完之后重装，这次启动钥匙串读不出来：不发新的一段，也不记任何东西。
        device.reinstall()
        device.syncedFails = true
        device.now = t0 + 30 * day
        XCTAssertEqual(device.evaluate(), .undetermined)
        XCTAssertNil(device.local)
        // 读得到了：还是当初那一段。
        device.syncedFails = false
        XCTAssertEqual(device.evaluate(), .ended)
    }

    func testLocalRecordIsWrittenBackWhenSyncedCopyIsMissing() throws {
        let device = Device(now: t0)
        device.syncedFails = true
        XCTAssertEqual(device.evaluate(), .undetermined)
        device.syncedFails = false
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 14))
        try device.synced.deleteAll()
        device.now = t0 + 3 * day
        XCTAssertEqual(device.evaluate(), .active(daysLeft: 11))
        XCTAssertEqual(device.synced.loadAll().count, 1)
    }

    func testSyncedCopyIsNotRewrittenOnEveryEvaluation() {
        let device = Device(now: t0)
        _ = device.evaluate()
        XCTAssertEqual(device.syncedWrites, 1)
        device.now = t0 + 600
        _ = device.evaluate()
        device.now = t0 + 3_600
        _ = device.evaluate()
        XCTAssertEqual(device.syncedWrites, 1, "一天内只有本机记录跟着走")
        device.now = t0 + day + 1
        _ = device.evaluate()
        XCTAssertEqual(device.syncedWrites, 2)
    }

    // MARK: - 临近结束的提示

    func testReminderOnlyInTheLastDays() {
        let calendar = Calendar(identifier: .gregorian)
        XCTAssertFalse(FreeTrial.showsReminder(state: .active(daysLeft: 4), dismissedAt: nil, now: t0, calendar: calendar))
        XCTAssertTrue(FreeTrial.showsReminder(state: .active(daysLeft: 3), dismissedAt: nil, now: t0, calendar: calendar))
        XCTAssertTrue(FreeTrial.showsReminder(state: .active(daysLeft: 1), dismissedAt: nil, now: t0, calendar: calendar))
        XCTAssertFalse(FreeTrial.showsReminder(state: .ended, dismissedAt: nil, now: t0, calendar: calendar))
        XCTAssertFalse(FreeTrial.showsReminder(state: .undetermined, dismissedAt: nil, now: t0, calendar: calendar))
        XCTAssertFalse(FreeTrial.showsReminder(state: nil, dismissedAt: nil, now: t0, calendar: calendar))
    }

    func testDismissedReminderStaysAwayForTheDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 5, hour: 12)))
        let state = FreeTrial.State.active(daysLeft: 2)
        XCTAssertFalse(FreeTrial.showsReminder(state: state, dismissedAt: noon, now: noon + 3_600, calendar: calendar))
        XCTAssertFalse(FreeTrial.showsReminder(state: state, dismissedAt: noon, now: noon + 11 * 3_600, calendar: calendar))
        XCTAssertTrue(FreeTrial.showsReminder(state: state, dismissedAt: noon, now: noon + 13 * 3_600, calendar: calendar))
    }

    // MARK: - 调试开关

    func testOverrideParsing() {
        XCTAssertEqual(FreeTrial.State(override: "active"), .active(daysLeft: 14))
        XCTAssertEqual(FreeTrial.State(override: "ENDED"), .ended)
        XCTAssertEqual(FreeTrial.State(override: "2"), .active(daysLeft: 2))
        XCTAssertEqual(FreeTrial.State(override: "99"), .active(daysLeft: 14))
        XCTAssertEqual(FreeTrial.State(override: "0"), .ended)
        XCTAssertNil(FreeTrial.State(override: "whatever"))
        XCTAssertNil(FreeTrial.State(override: nil))
    }
}

/// 门禁与体验期：体验中放行、不弹订阅页；结束后拦下；订阅了的人看不到体验期。
@MainActor
final class FreeTrialGateTests: XCTestCase {
    private func makeHost() -> ServerProfile {
        let host = ServerProfile()
        host.name = "web"
        host.host = "example.com"
        return host
    }

    private func makeStore(_ status: SubscriptionStore.Status, trial: FreeTrial.State) async -> SubscriptionStore {
        let subscriptions = SubscriptionStore(fixed: status, trial: { trial })
        await subscriptions.refresh()
        return subscriptions
    }

    func testTrialAllowsWithoutPaywall() async {
        let subscriptions = await makeStore(.inactive, trial: .active(daysLeft: 5))
        XCTAssertTrue(subscriptions.isEntitled)
        XCTAssertFalse(subscriptions.isSubscribed)
        XCTAssertEqual(subscriptions.access, .trial(daysLeft: 5))
        var ran = 0
        XCTAssertTrue(subscriptions.require { ran += 1 })
        XCTAssertEqual(ran, 1)
        XCTAssertNil(subscriptions.paywallRequest)

        let store = MobileStore()
        store.subscription = subscriptions
        store.requestConnect(makeHost(), kind: .terminal)
        XCTAssertNotNil(store.openTarget)
        XCTAssertNil(subscriptions.paywallRequest)
    }

    func testEndedTrialBlocksAndShowsPaywall() async {
        let subscriptions = await makeStore(.inactive, trial: .ended)
        XCTAssertFalse(subscriptions.isEntitled)
        XCTAssertEqual(subscriptions.access, .trialEnded)
        var ran = 0
        XCTAssertFalse(subscriptions.require { ran += 1 })
        XCTAssertEqual(ran, 0)
        XCTAssertNotNil(subscriptions.paywallRequest)
        // 买成功后接着做。
        subscriptions.apply(.active(productID: SubscriptionStore.yearlyID, expires: nil))
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(subscriptions.access, .subscribed)
    }

    func testUndeterminedTrialDoesNotBlock() async {
        let subscriptions = await makeStore(.inactive, trial: .undetermined)
        XCTAssertTrue(subscriptions.isEntitled)
        XCTAssertEqual(subscriptions.access, .unsubscribed)
    }

    /// 体验中打开订阅页（设置里的入口）后回前台重新判定：不能把订阅页关掉，也不能当成买成功。
    func testTrialRefreshDoesNotDismissAnOpenPaywall() async {
        let subscriptions = await makeStore(.inactive, trial: .active(daysLeft: 2))
        subscriptions.paywallPresented = true
        await subscriptions.refresh()
        XCTAssertTrue(subscriptions.paywallPresented)
    }

    func testEndingWhileRunningBlocksTheNextAction() async {
        let state = StateBox(.active(daysLeft: 1))
        let subscriptions = SubscriptionStore(fixed: .inactive, trial: { state.value })
        await subscriptions.refresh()
        XCTAssertTrue(subscriptions.require {})
        state.value = .ended
        await subscriptions.refresh()
        XCTAssertFalse(subscriptions.require {})
        XCTAssertNotNil(subscriptions.paywallRequest)
    }

    func testSubscribersSeeNoTrial() async {
        for trial: FreeTrial.State in [.active(daysLeft: 3), .ended] {
            let yearly = await makeStore(.active(productID: SubscriptionStore.yearlyID, expires: nil), trial: trial)
            XCTAssertEqual(yearly.access, .subscribed)
            XCTAssertTrue(yearly.isEntitled)
            let lifetime = await makeStore(.active(productID: SubscriptionStore.lifetimeID, expires: nil), trial: trial)
            XCTAssertEqual(lifetime.access, .subscribed)
        }
    }

    func testWithoutTrialSourceBehavesAsBefore() async {
        let subscriptions = SubscriptionStore(fixed: .inactive)
        await subscriptions.refresh()
        XCTAssertFalse(subscriptions.isEntitled)
        XCTAssertEqual(subscriptions.access, .unsubscribed)
    }

    /// 启动时恢复标签要等体验期也判定出来，否则体验中的人上次的会话开不回来。
    func testWaitUntilResolvedWaitsForTheTrial() async {
        let subscriptions = SubscriptionStore(fixed: .inactive, trial: { .active(daysLeft: 9) })
        XCTAssertFalse(subscriptions.isEntitled)
        async let waited: Void = subscriptions.waitUntilResolved()
        await subscriptions.refresh()
        await waited
        XCTAssertTrue(subscriptions.isEntitled)
    }
}

private final class StateBox: @unchecked Sendable {
    var value: FreeTrial.State
    init(_ value: FreeTrial.State) { self.value = value }
}
