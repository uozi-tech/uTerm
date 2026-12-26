import XCTest
@testable import uTerm

/// 旧控制台迁成 bot。全是临时目录里现造的数据。
@MainActor
final class BotMigrationTests: XCTestCase {
    private var base: URL!
    private var defaults: UserDefaults!
    private let suite = "BotMigrationTests-\(UUID().uuidString)"
    private let id = UUID()

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appending(path: "bot-migration-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }

    private var legacy: ConsoleChatStorage { .legacyConsole(id, base: base) }
    private var migrated: ConsoleChatStorage { ConsoleChatStorage(botID: id, base: base) }

    private func saveConsoles(_ ids: [UUID]) throws {
        // 旧版存的样子，带一个早就不用的键。
        let list = ids.map { ["id": $0.uuidString, "name": "triage", "directory": "/srv/shop", "startPrompt": "/triage", "model": "opus", "remoteControl": true] as [String: Any] }
        defaults.set(try JSONSerialization.data(withJSONObject: list), forKey: DefaultsKey.consoleProfiles)
    }

    /// 目录里每个文件的内容：比「动没动过」用。
    private func contents(of directory: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for case let url as URL in FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])!
        where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            found[url.path.replacingOccurrences(of: directory.path, with: "")] = try Data(contentsOf: url)
        }
        return found
    }

    /// 一份什么都有的旧记录：附件、批了没交出去的卡片、没答的权限、排着的话。
    private func fillLegacy() throws -> (card: String, sent: String, unsent: String) {
        let plan = ConsolePlanCard(planID: "P1", title: "两项", items: [
            ConsolePlanItem(key: "pr#1", summary: "合并"), ConsolePlanItem(key: "pr#2", summary: "关闭"), ConsolePlanItem(key: "pr#3", summary: "回复")])
        let card = ConsoleChatItem(role: .claude, kind: .plan, text: "两项", plan: plan, itemStates: [
            "pr#1": ConsoleItemState(status: ConsoleWire.ItemStatus.executed), "pr#2": ConsoleItemState(status: ConsoleWire.ItemStatus.approved)])
        var sent = ConsoleChatItem(role: .user, kind: .message, text: "看看这张图",
                                   attachments: [try legacy.store(Data([1, 2, 3]), name: "shot.png", mime: nil)], delivered: true)
        sent.receipt = ConsoleWire.Receipt.read
        let unsent = ConsoleChatItem(role: .user, kind: .message, text: "还没交", delivered: false)
        let permission = ConsoleChatItem(role: .claude, kind: .permission, text: "x",
                                         permission: ConsolePermissionRequest(requestID: "abcde", toolName: "Bash", description: "x"))
        var archive = ConsoleChatArchive(items: [sent, card, permission, unsent], sessionIDs: ["old", "current"])
        archive.inbox.enqueue { ConsoleEvent(seq: $0, kind: ConsoleWire.EventKind.planAction, messageID: card.id, planID: "P1", itemKey: "pr#2", action: "approve") }
        archive.inbox.enqueue { ConsoleEvent(seq: $0, kind: ConsoleWire.EventKind.message, messageID: unsent.id, text: "还没交") }
        try legacy.save(archive)
        return (card.id, sent.id, unsent.id)
    }

    func testMovesEverythingOverAndLeavesTheOldDataAlone() throws {
        try saveConsoles([id])
        let ids = try fillLegacy()
        let before = try contents(of: legacy.directory)
        let list = defaults.data(forKey: DefaultsKey.consoleProfiles)
        let store = BotStore(defaults: defaults)
        BotMigration.run(store: store, base: base)

        let bot = try XCTUnwrap(store.profiles.first)
        var expected = BotProfile(id: id, name: "triage", directory: "/srv/shop", startPrompt: "/triage", tool: .claude, model: "opus",
                                  approvalMode: .ask, sessionID: "current")
        (expected.runsAlone, expected.approvalSource) = (nil, .console)
        XCTAssertEqual(bot, expected, "编号不变：手机上还是同一个；接着最后那个会话；要不要自动运行还没决定，审批方式照原来的")
        let archive = migrated.load()
        XCTAssertEqual(archive.items.map(\.text), ["看看这张图", "两项", "x", "还没交"])
        XCTAssertEqual(try Data(contentsOf: migrated.url(for: try XCTUnwrap(archive.items[0].attachments.first))), Data([1, 2, 3]))
        XCTAssertNil(archive.items[0].dropped, "交出去过的不动")
        XCTAssertEqual(archive.items[1].itemStates?["pr#1"]?.status, ConsoleWire.ItemStatus.executed)
        XCTAssertNil(archive.items[1].itemStates?["pr#2"], "批准没交出去：按钮放回来")
        XCTAssertEqual(archive.items[2].verdict, "resolved")
        XCTAssertEqual(archive.items[3].dropped, true)
        XCTAssertTrue(archive.inbox.isEmpty, "不替用户再交一遍")
        XCTAssertEqual(archive.items.map(\.id).first, ids.sent)

        XCTAssertEqual(try contents(of: legacy.directory), before, "旧记录一个字节都没动")
        XCTAssertEqual(defaults.data(forKey: DefaultsKey.consoleProfiles), list)
    }

    /// 第一次打开新版：连上 `agentd` 就停在那里，不开会话、不替用户说话（开场白、没交出去的都不发），不花额度。
    func testFirstLaunchSendsNothing() async throws {
        try saveConsoles([id])
        _ = try fillLegacy()
        let store = BotStore(defaults: defaults), agentd = FakeAgentd(), base = base!
        BotMigration.run(store: store, base: base)
        let runtime = BotRuntime(store: store, environment: .fake(host: AgentdHost(writers: AgentSessionWriters(), connect: { try agentd.connect() })),
                                 makeHub: { ConsoleChatHub(consoleID: $0, storage: ConsoleChatStorage(botID: $0, base: base)) })
        runtime.startAll()
        await waitFor("连上") { runtime.state(for: self.id) == .running }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Set(agentd.methods), ["session.list"])
    }

    /// 再来几遍：不覆盖用户之后的改动，删掉的不会再冒出来；后来在旧版里新建的照样迁。
    func testRunningAgainChangesNothing() throws {
        try saveConsoles([id])
        _ = try fillLegacy()
        let store = BotStore(defaults: defaults)
        BotMigration.run(store: store, base: base)
        store.update(id) { $0.name = "改过名"; $0.sessionID = "newer" }
        let hub = ConsoleChatHub(consoleID: id, storage: migrated)
        hub.note("迁完之后的")
        hub.saveNow()
        let after = try contents(of: migrated.directory)

        BotMigration.run(store: store, base: base)
        BotMigration.run(store: BotStore(defaults: defaults), base: base)
        XCTAssertEqual(BotStore(defaults: defaults).profiles.map(\.name), ["改过名"])
        XCTAssertEqual(store.profile(id)?.sessionID, "newer")
        XCTAssertEqual(try contents(of: migrated.directory), after)

        store.remove(id)
        let other = UUID()
        try saveConsoles([id, other])
        BotMigration.run(store: store, base: base)
        XCTAssertEqual(store.profiles.map(\.id), [other])
        XCTAssertNil(store.profile(other)?.sessionID, "没聊过的：没有会话可接")
    }

    /// 拷完、还没记进列表就退出了；或者拷到一半退出了：下次接着迁，结果一样。
    func testResumesAfterAnInterruption() throws {
        try saveConsoles([id])
        _ = try fillLegacy()
        let bots = base.appending(path: "Bots", directoryHint: .isDirectory)
        let partial = bots.appending(path: ".migrating-" + id.uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: partial.appending(path: "chat.json"))
        BotMigration.run(store: BotStore(defaults: defaults), base: base)
        let once = try contents(of: bots)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))

        defaults.removeObject(forKey: DefaultsKey.botProfiles)
        defaults.removeObject(forKey: DefaultsKey.botMigratedConsoles)
        let store = BotStore(defaults: defaults)
        BotMigration.run(store: store, base: base)
        XCTAssertEqual(store.profile(id)?.sessionID, "current")
        XCTAssertEqual(try contents(of: bots), once)
    }

    /// 读不懂的记录：原样拷过去，不拿空的盖掉。
    func testKeepsAnUnreadableChat() throws {
        try saveConsoles([id])
        try FileManager.default.createDirectory(at: legacy.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: legacy.archiveURL)
        let store = BotStore(defaults: defaults)
        BotMigration.run(store: store, base: base)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(try Data(contentsOf: migrated.archiveURL), Data("not json".utf8))
    }
}
