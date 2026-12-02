import XCTest
@testable import uTerm

/// 置顶经 iCloud KVS 同步：按主机挑新的、旧数据并在一起、Mac 自己（`.local`）与它的设备 ID 互换、取消置顶也传过去。
/// 两台「设备」各用一次性的 `UserDefaults(suiteName:)`，共用一个内存里的 KVS；不碰标准偏好和真的 iCloud。
@MainActor
final class AgentHistoryPinsSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_795_000_000)
    private let macID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let phoneID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private var cloud: PinsInMemoryKeyValueStore!

    override func setUp() async throws {
        try await super.setUp()
        cloud = PinsInMemoryKeyValueStore()
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "AgentHistoryPinsSyncTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func key(_ id: String, _ tool: AgentHistoryTool = .claude) -> AgentHistoryPinKey {
        AgentHistoryPinKey(tool: tool, sessionID: id)
    }

    private func state(_ ids: [String], at date: Date?) -> AgentHistoryPinHostState {
        AgentHistoryPinHostState(entries: ids.map { AgentHistoryPinEntry(key: key($0), pinnedAt: t0) }, modifiedAt: date)
    }

    // MARK: 纯函数

    func testMergePicksTheNewerSideForEachHost() {
        let local = ["server:A": state(["a"], at: t0.addingTimeInterval(10)),
                     "server:B": state(["b"], at: t0)]
        let remote = ["server:A": state(["x"], at: t0),
                      "server:B": state(["y"], at: t0.addingTimeInterval(10)),
                      "server:C": state([], at: t0)]
        let merged = AgentHistoryPinSyncing.merge(local: local, remote: remote, now: t0)
        XCTAssertEqual(merged["server:A"], local["server:A"], "本机改得晚")
        XCTAssertEqual(merged["server:B"], remote["server:B"], "别的设备改得晚")
        XCTAssertEqual(merged["server:C"], remote["server:C"], "只在别的设备上的（含全取消了的）照收")
    }

    func testPinsFromBeforeSyncAreUnionedNotDropped() {
        let now = t0.addingTimeInterval(99)
        let local = ["server:A": state(["mine", "both"], at: nil), "server:Z": state(["only"], at: nil)]
        let remote = ["server:A": state(["theirs", "both"], at: t0)]
        let merged = AgentHistoryPinSyncing.merge(local: local, remote: remote, now: now)
        XCTAssertEqual(merged["server:A"]?.entries.map(\.key), [key("theirs"), key("both"), key("mine")],
                       "先放别的设备的顺序，再接本机多出来的")
        XCTAssertEqual(merged["server:A"]?.modifiedAt, now)
        XCTAssertEqual(merged["server:Z"], state(["only"], at: now), "只在本机的旧数据记成现在改的，好推出去")
    }

    func testLocalHostIsPublishedUnderTheMacDeviceID() {
        let mac = AgentHistoryPinHost.pairedMac(macID).stored
        let out = AgentHistoryPinSyncing.outbound(["local": state(["a"], at: t0)], selfDevice: macID)
        XCTAssertEqual(Array(out.keys), [mac])
        let back = AgentHistoryPinSyncing.inbound([mac: state(["a"], at: t0)], selfDevice: macID)
        XCTAssertEqual(Array(back.keys), ["local"])
        let otherMac = AgentHistoryPinSyncing.inbound([mac: state(["a"], at: t0)], selfDevice: phoneID)
        XCTAssertEqual(Array(otherMac.keys), [mac], "别的设备上照旧是「配对的 Mac」")
    }

    func testRemoteEncodingRoundTripsAndSkipsUnknownEntries() throws {
        let states = ["server:A": state(["a", "b"], at: t0)]
        let data = try XCTUnwrap(AgentHistoryPinSyncing.encodeRemote(states))
        XCTAssertEqual(AgentHistoryPinSyncing.decodeRemote(data), states)
        XCTAssertEqual(AgentHistoryPinSyncing.encodeRemote(states), data, "内容一样字节也一样，不会白推")
        let json = #"{"server:A":{"entries":[{"key":"vim:1","pinnedAt":0},{"key":"claude:a","pinnedAt":0}],"modifiedAt":5}}"#
        XCTAssertEqual(AgentHistoryPinSyncing.decodeRemote(Data(json.utf8))["server:A"]?.entries.map(\.key), [key("a")])
        XCTAssertTrue(AgentHistoryPinSyncing.decodeRemote(Data("nope".utf8)).isEmpty)
    }

    // MARK: 两台设备

    func testMacPinsShowUpOnThePhoneAndUnpinComesBack() throws {
        let server = UUID()
        let macDefaults = try makeDefaults(), phoneDefaults = try makeDefaults()
        let mac = AgentHistoryPinsSync(defaults: macDefaults, store: cloud, selfDevice: { self.macID }, now: { self.t0 })
        let phone = AgentHistoryPinsSync(defaults: phoneDefaults, store: cloud, selfDevice: { self.phoneID },
                                         now: { self.t0 })
        mac.start()
        phone.start()

        // Mac 上：SSH 主机置顶两条，本机终端置顶一条。
        let macServer = AgentHistoryPins(host: .server(server), defaults: macDefaults, now: { self.t0 })
        macServer.pin(key("a"))
        macServer.pin(key("b", .codex))
        AgentHistoryPins(host: .local, defaults: macDefaults, now: { self.t0 }).pin(key("here"))
        mac.sync(force: false)
        phone.sync(force: true)

        let phoneServer = AgentHistoryPins(host: .server(server), defaults: phoneDefaults,
                                           now: { self.t0.addingTimeInterval(60) })
        XCTAssertEqual(phoneServer.keys, [key("a"), key("b", .codex)], "同一台 SSH 主机，顺序不变")
        XCTAssertEqual(AgentHistoryPins(host: .pairedMac(macID), defaults: phoneDefaults).keys, [key("here")],
                       "Mac 自己的置顶在手机上记在这台 Mac 名下")
        XCTAssertTrue(AgentHistoryPins(host: .local, defaults: phoneDefaults).keys.isEmpty)

        // 手机上取消一条、全取消另一台。
        phoneServer.unpin(key("a"))
        AgentHistoryPins(host: .pairedMac(macID), defaults: phoneDefaults,
                         now: { self.t0.addingTimeInterval(60) }).unpin(key("here"))
        phone.sync(force: false)
        mac.sync(force: true)
        XCTAssertEqual(macServer.keys, [key("b", .codex)], "Mac 上开着的列表跟着变")
        XCTAssertTrue(AgentHistoryPins(host: .local, defaults: macDefaults).keys.isEmpty, "全取消了也传过去")
    }

    func testEditsOnDifferentHostsAtTheSameTimeBothSurvive() throws {
        let one = UUID(), two = UUID()
        let macDefaults = try makeDefaults(), phoneDefaults = try makeDefaults()
        let mac = AgentHistoryPinsSync(defaults: macDefaults, store: cloud, selfDevice: { self.macID }, now: { self.t0 })
        let phone = AgentHistoryPinsSync(defaults: phoneDefaults, store: cloud, selfDevice: { self.phoneID },
                                         now: { self.t0 })
        mac.start()
        phone.start()

        AgentHistoryPins(host: .server(one), defaults: macDefaults, now: { self.t0 }).pin(key("m"))
        mac.sync(force: false)
        // 手机还没收到就改了另一台，推上去时盖掉了 Mac 那份。
        AgentHistoryPins(host: .server(two), defaults: phoneDefaults, now: { self.t0 }).pin(key("p"))
        let macOnly = cloud.object(forKey: DefaultsKey.agentHistoryPinnedSessions)
        cloud.removeObject(forKey: DefaultsKey.agentHistoryPinnedSessions)
        phone.sync(force: false)
        XCTAssertNotNil(macOnly)

        // Mac 收到手机那份（没有它那台主机），合并后推回去；手机再收一次。
        mac.sync(force: true)
        phone.sync(force: true)
        for defaults in [macDefaults, phoneDefaults] {
            XCTAssertEqual(AgentHistoryPins(host: .server(one), defaults: defaults).keys, [key("m")])
            XCTAssertEqual(AgentHistoryPins(host: .server(two), defaults: defaults).keys, [key("p")])
        }
    }

    func testExternalChangeNotificationAppliesWithoutAnExplicitSync() throws {
        let server = UUID()
        let phoneDefaults = try makeDefaults()
        let phone = AgentHistoryPinsSync(defaults: phoneDefaults, store: cloud, selfDevice: { self.phoneID },
                                         now: { self.t0 })
        phone.start()
        let pins = AgentHistoryPins(host: .server(server), defaults: phoneDefaults)

        let data = try XCTUnwrap(AgentHistoryPinSyncing.encodeRemote([AgentHistoryPinHost.server(server).stored:
                                                                         state(["a"], at: t0)]))
        cloud.set(data, forKey: DefaultsKey.agentHistoryPinnedSessions)
        NotificationCenter.default.post(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud,
                                        userInfo: [NSUbiquitousKeyValueStoreChangedKeysKey:
                                                    [DefaultsKey.agentHistoryPinnedSessions]])
        XCTAssertEqual(pins.keys, [key("a")], "开着的列表收到就显示")
    }

    func testAppLaunchEntryDoesNotStartInTestHost() throws {
        let sync = AgentHistoryPinsSync(defaults: try makeDefaults(), store: cloud, selfDevice: { self.macID })
        sync.startForAppLaunch()
        XCTAssertFalse(sync.isStarted)
    }
}

private final class PinsInMemoryKeyValueStore: NSUbiquitousKeyValueStore {
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Data?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func synchronize() -> Bool { true }
}
