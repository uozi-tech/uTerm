import XCTest
@testable import uTerm

/// 同时开着两个 uTerm 时只有一个管 bot。
@MainActor
final class BotOwnershipTests: XCTestCase {
    private let path = FileManager.default.temporaryDirectory.appending(path: "bots-\(UUID().uuidString)/bots.lock").path

    func testOnlyOneOwnsTheBotsAndTheOtherTakesOver() async throws {
        let first = BotOwnership(path: path), second = BotOwnership(path: path)
        var firstChanges: [Bool] = [], secondChanges: [Bool] = []
        first.take { firstChanges.append($0) }
        second.take { secondChanges.append($0) }
        XCTAssertEqual(firstChanges, [true])
        XCTAssertEqual(secondChanges, [false], "第二个不管")
        XCTAssertFalse(second.isHeld)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(secondChanges, [false], "前一个还在，就一直等着")
        first.release()
        await waitFor("前一个没了就接手") { second.isHeld }
        XCTAssertEqual(secondChanges, [false, true])
        second.release()
    }

    /// 不管的那个：不连、不发，说明原因；接手之后照常。
    func testABotStaysQuietUntilItIsOurs() async throws {
        let agentd = FakeAgentd()
        let host = AgentdHost(writers: AgentSessionWriters(), retryDelays: [], connect: { try agentd.connect() })
        var isOwner = false
        var environment = BotRuntime.Environment.fake(host: host)
        environment.isOwner = { isOwner }
        let directory = FileManager.default.temporaryDirectory.appending(path: "bots-\(UUID().uuidString)")
        let suite = "bot-ownership-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BotStore(defaults: defaults)
        let runtime = BotRuntime(store: store, environment: environment,
                                 makeHub: { ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(botID: $0, base: directory)) })
        let profile = BotProfile(name: "b", directory: "/srv/shop")
        store.upsert(profile)
        runtime.startAll()
        guard case .failed = runtime.state(for: profile.id) else { return XCTFail("要说明原因：\(runtime.state(for: profile.id))") }
        try runtime.hub(for: profile.id)?.send(text: "做", files: [])
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(agentd.connections, 0)
        isOwner = true
        runtime.startAll()
        await waitFor("接手后把排着的交过去") { agentd.methods.contains("turn.send") }
    }
}
