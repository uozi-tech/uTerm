import XCTest
@preconcurrency import Network
@testable import uTerm

/// 控制台经远控链路到设备上（66 号列表、67 / 68 号请求与回复）：线格式、聊天的增量同步（版本号）、Mac 上办请求的规则，
/// 以及真的 `RemoteMacClient` 对真的 `RemoteHostServer` 走一遍：列表推到设备、设备取聊天、发消息、按卡片、答权限。
/// 控制台是假的（临时目录里的聊天，不起 Claude）。
@MainActor
final class RemoteConsoleTests: XCTestCase {
    private var directory: URL!
    private var suite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "remote-console-\(UUID().uuidString.prefix(6))")
        suite = "remote-console-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        RemoteRegistrySessions.consoleCatalog = nil
        RemoteRegistrySessions.consoleTerminal = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func fixture() -> (ConsoleProfileStore, ConsoleRuntime, ConsoleProfile) {
        let store = ConsoleProfileStore(defaults: UserDefaults(suiteName: suite)!)
        let base = directory!
        let runtime = ConsoleRuntime(store: store, makeHub: { id in
            ConsoleChatHub(consoleID: id, storage: ConsoleChatStorage(directory: base.appending(path: id.uuidString)))
        })
        let profile = ConsoleProfile(name: "nginx-ui", directory: "/srv/nginx-ui", startPrompt: "/triage")
        store.upsert(profile)
        return (store, runtime, profile)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func test_wire_kinds_and_payloads_round_trip() throws {
        XCTAssertEqual(RemoteMessage.Kind.consoles.rawValue, 66)
        XCTAssertEqual(RemoteMessage.Kind.consoleRequest.rawValue, 67)
        XCTAssertEqual(RemoteMessage.Kind.consoleReply.rawValue, 68)
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.consoles))
        let request = RemoteConsoleRequest(action: .send, console: UUID(), text: "批准 2155",
                                           files: [.init(name: "a.png", data: Data([1, 2]))])
        XCTAssertEqual(try RemoteJSON.decode(RemoteConsoleRequest.self, from: RemoteJSON.encode(request)), request)
        let reply = RemoteConsoleReply(requestID: request.requestID, revision: 7,
                                       items: [ConsoleChatItem(date: Date(timeIntervalSince1970: 1_795_000_000), role: .user,
                                                                       kind: .message, text: "x")], reset: true)
        XCTAssertEqual(try RemoteJSON.decode(RemoteConsoleReply.self, from: RemoteJSON.encode(reply)), reply)
        var unknown = request
        unknown.action = "teleport"
        XCTAssertNil(unknown.knownAction, "更新的设备发来的动作：认不出，不解码失败")
    }

    /// 版本号：设备只取变了的记录；改了一条（送达、卡片状态）只回那一条；清空过或比这次启动还旧的请求整份重给。
    func test_history_returns_only_what_changed_since_the_revision() throws {
        let (_, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        try hub.send(text: "看一下", files: [])
        let first = hub.remoteHistory(since: nil)
        XCTAssertTrue(first.reset)
        XCTAssertEqual(first.items.map(\.text), ["看一下"])

        XCTAssertEqual(hub.remoteHistory(since: first.revision).items, [], "没变：什么都不给")
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "好"), files: [])
        let second = hub.remoteHistory(since: first.revision)
        XCTAssertFalse(second.reset)
        XCTAssertEqual(second.items.map(\.text), ["好"])
        XCTAssertGreaterThan(second.revision, first.revision)

        _ = hub.remoteHistory(since: second.revision)
        Task { _ = await hub.poll(cursor: 0, waitSeconds: 0) }
        let delivered = hub.remoteHistory(since: second.revision)
        // poll 把用户那条标成送达（在下一拍）：只回那一条。
        if !delivered.items.isEmpty { XCTAssertEqual(delivered.items.map(\.text), ["看一下"]) }

        hub.clearHistory()
        XCTAssertTrue(hub.remoteHistory(since: second.revision).reset, "清空过：整份重来")
        XCTAssertTrue(hub.remoteHistory(since: 1).reset, "比这次启动还旧：整份重来")
    }

    /// 列表里的「等着你」与「最近一件要注意的事」：计划卡片待批准的项、没答的权限确认。
    func test_catalog_counts_what_waits_and_reports_attention() throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        let plan = ConsolePlanCard(planID: "P1", title: "nginx-ui：2 项待批准", items: [
            ConsolePlanItem(key: "pr#1", summary: "合并"), ConsolePlanItem(key: "pr#2", summary: "合并")])
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))
        _ = try hub.post(ConsolePost(kind: ConsoleWire.PostKind.permissionRequest, permission: ConsolePermissionRequest(
            requestID: "abcde", toolName: "Bash", description: "Merge PR #1")), files: [])
        var info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertEqual(info.waiting, 3)
        XCTAssertEqual(info.attention?.kind, "permission")
        XCTAssertEqual(info.attention?.text, "Bash · Merge PR #1")
        let seq = try XCTUnwrap(info.attention?.seq)

        hub.planAction(itemID: card.id, key: "pr#1", action: .approve)
        info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertEqual(info.waiting, 2)
        XCTAssertEqual(info.attention?.seq, seq, "卡片状态变了不算新的一件事（不再发一次通知）")
        XCTAssertNil(info.bridgeOutdated, "没连桥接时不报过期")

        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertEqual(info.bridgeOutdated, true, "跑着旧桥接：推给手机")
        let roundTripped = try RemoteJSON.decode(RemoteConsoleInfo.self, from: RemoteJSON.encode(info))
        XCTAssertEqual(roundTripped.bridgeOutdated, true)

        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: ConsoleRuntime.bundledBridgeDigest))
        info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertNil(info.bridgeOutdated, "换上当前包里的桥接：不再报过期")
        XCTAssertEqual(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: false), [], "没打开「允许打开本机终端」：不报")
    }

    /// 2026-12-04 用户报：手机上点「重新启动」后不跳到终端。停止 / 重新启动把控制台的 shell 收掉时，报给设备的
    /// 「Claude 连着聊天」要当场变成没连上（原来旧桥接最后一次联系后的 75 秒里一直报连着，手机据此不开终端）；
    /// 新起的 Claude 的桥接 hello 之后才再报连着。
    func test_catalog_reports_claude_disconnected_as_soon_as_the_console_shell_is_torn_down() throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        runtime.adoptInstanceForTesting(profile.id)
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm"))
        var info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertTrue(info.connected)
        XCTAssertEqual(info.bridgeOutdated, true)

        runtime.stop(profile.id)
        info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertFalse(info.connected, "shell 收掉了：旧桥接不再算连着")
        XCTAssertNil(info.bridgeOutdated, "「还在运行旧版桥接」的提示也收掉")

        // 重新启动后新的 shell 起来、Claude 还在终端里等确认：设备据此打开终端。
        info.state = RemoteConsoleState.running.rawValue
        info.terminal = UUID()
        XCTAssertEqual(info.terminalAwaitingClaude, info.terminal)

        hub.hello(ConsoleBridgeHello(version: "2", transport: "uterm", digest: ConsoleRuntime.bundledBridgeDigest))
        XCTAssertTrue(try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first).connected)
    }

    /// 多选的一项：设备带着选项按下去；还不认选项的旧手机只会发「批准」，Mac 不收、告诉它去更新（否则 Claude 收到一个
    /// 不知道选了哪个的批准）。
    func test_choices_go_through_and_old_clients_are_told_to_update() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        let plan = ConsolePlanCard(planID: "P1", title: "1 项待决定", items: [
            ConsolePlanItem(key: "probe_config", summary: "probe_config 对 api:write", options: [
                ConsolePlanOption(id: "hide", label: "隐藏"), ConsolePlanOption(id: "keep", label: "保持"),
            ]),
        ])
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))

        let old = await ConsoleRemote.perform(RemoteConsoleRequest(action: .planAction, console: profile.id, item: card.id,
                                                                   key: "probe_config", planAction: "approve"),
                                              store: store, runtime: runtime, allowed: true)
        XCTAssertNotNil(old.error, "旧手机按「批准」：拒绝并说明")
        XCTAssertNil(hub.items.last?.itemStates?["probe_config"])

        let chosen = await ConsoleRemote.perform(RemoteConsoleRequest(action: .planAction, console: profile.id, item: card.id,
                                                                      key: "probe_config", planAction: "choose", option: "keep"),
                                                 store: store, runtime: runtime, allowed: true)
        XCTAssertNil(chosen.error)
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, option: "keep"))
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.option), ["keep"])
    }

    /// 设备上按「其他」自己写答复：Mac 记下、交给 Claude；空的、没指明哪一项的、处理过的项回错误。
    /// 没有选项的项也收（2026-12-14 起「改措辞」换成「其他」，40dbbeaec）：写的是想法、不是批准，交给 Claude 的说明里写明。
    func test_devices_answer_a_choice_in_their_own_words() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        let plan = ConsolePlanCard(planID: "P1", title: "2 项待决定", items: [
            ConsolePlanItem(key: "probe_config", summary: "probe_config 对 api:write", options: [
                ConsolePlanOption(id: "hide", label: "隐藏"), ConsolePlanOption(id: "keep", label: "保持"),
            ]),
            ConsolePlanItem(key: "pr#1", summary: "merge"),
        ])
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))
        func answer(_ key: String?, _ text: String?) async -> RemoteConsoleReply {
            await ConsoleRemote.perform(RemoteConsoleRequest(action: .answer, console: profile.id, text: text,
                                                             item: card.id, key: key),
                                        store: store, runtime: runtime, allowed: true)
        }
        let blank = await answer("probe_config", "  ")
        XCTAssertNotNil(blank.error)
        let keyless = await answer(nil, "x")
        XCTAssertNotNil(keyless.error)
        XCTAssertNil(hub.items.last?.itemStates?["probe_config"])

        let plain = await answer("pr#1", "先别合")
        XCTAssertNil(plain.error, "没有选项的项也收：卡片上是「其他」")
        XCTAssertEqual(hub.items.last?.itemStates?["pr#1"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, answer: "先别合"))
        let plainAgain = await answer("pr#1", "还是合吧")
        XCTAssertNotNil(plainAgain.error, "处理过的项不再收")

        let done = await answer("probe_config", "只对匿名隐藏")
        XCTAssertNil(done.error)
        XCTAssertEqual(hub.items.last?.itemStates?["probe_config"],
                       ConsoleItemState(status: ConsoleWire.ItemStatus.approved, answer: "只对匿名隐藏"))
        let again = await answer("probe_config", "改主意了")
        XCTAssertNotNil(again.error, "处理过的项不再收")
        let events = await hub.poll(cursor: 0, waitSeconds: 0).events
        XCTAssertEqual(events.map(\.kind), [ConsoleWire.EventKind.message, ConsoleWire.EventKind.message])
        let plainText = try XCTUnwrap(events.first?.text)
        XCTAssertTrue(plainText.hasPrefix("[plan-answer] pr#1 plan=P1\n"), plainText)
        XCTAssertTrue(plainText.contains("NOT an approval"), "没有选项的项上写的想法不算批准：\(plainText)")
        XCTAssertTrue(plainText.hasSuffix("```\n先别合\n```"), plainText)
        let choiceText = try XCTUnwrap(events.last?.text)
        XCTAssertTrue(choiceText.hasPrefix("[plan-answer] probe_config plan=P1\n"), choiceText)
        XCTAssertFalse(choiceText.contains("NOT an approval"), "要选的项上的答复是决定，照做")
        XCTAssertTrue(choiceText.contains("只对匿名隐藏"))
    }

    /// 旧手机不认「执行中」「已转到新卡片」，照出按钮：按了 Mac 回错误（以前不吭声、什么都没发生）。
    func test_buttons_on_items_no_longer_pending_are_refused() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: ConsolePlanCard(
            planID: "P1", title: "1 项", items: [ConsolePlanItem(key: "pr#1", summary: "merge")])), files: []))
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.cardUpdate, update: ConsoleCardUpdate(
            planID: "P1", itemKey: "pr#1", status: ConsoleWire.ItemStatus.inProgress)), files: [])
        let reply = await ConsoleRemote.perform(RemoteConsoleRequest(action: .planAction, console: profile.id, item: card.id,
                                                                     key: "pr#1", planAction: "skip"),
                                                store: store, runtime: runtime, allowed: true)
        XCTAssertNotNil(reply.error)
        XCTAssertEqual(hub.itemStatus(itemID: card.id, key: "pr#1"), ConsoleWire.ItemStatus.inProgress)
    }

    /// 设备改 / 撤回自己发的消息：Mac 照办；做不成（旧桥接、不是自己的消息）回原因。
    func test_devices_edit_and_recall_messages() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        try hub.send(text: "看一下 #1", files: [])
        try hub.send(text: "看一下 #2", files: [])
        let first = try XCTUnwrap(hub.items.first), second = try XCTUnwrap(hub.items.last)

        let edited = await ConsoleRemote.perform(RemoteConsoleRequest(action: .edit, console: profile.id, text: "看一下 #3",
                                                                      item: first.id),
                                                 store: store, runtime: runtime, allowed: true)
        XCTAssertNil(edited.error)
        let recalled = await ConsoleRemote.perform(RemoteConsoleRequest(action: .recall, console: profile.id, item: second.id),
                                                   store: store, runtime: runtime, allowed: true)
        XCTAssertNil(recalled.error)
        XCTAssertEqual(hub.items.map(\.text), ["看一下 #3", ConsoleCopy.recalledPlaceholder])
        XCTAssertEqual(hub.items.map(\.recalled), [nil, true])

        let again = await ConsoleRemote.perform(RemoteConsoleRequest(action: .recall, console: profile.id, item: second.id),
                                                store: store, runtime: runtime, allowed: true)
        XCTAssertEqual(again.error, ConsoleMessageRevisionError.notRevisable.errorDescription)
        let missing = await ConsoleRemote.perform(RemoteConsoleRequest(action: .edit, console: profile.id, text: "x"),
                                                  store: store, runtime: runtime, allowed: true)
        XCTAssertNotNil(missing.error)
    }

    /// 用户报的：控制台的 Claude 会话（跑 Workflow 的那个）Mac 的 Code 标签页里藏着，iPhone 上却在历史列表里多出一行、
    /// 和顶上的控制台重复——设备不知道哪些会话是控制台的。列表里每个控制台带上它用过的会话 ID。
    func test_catalog_carries_the_console_session_ids() throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: "console-s1"))
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: "console-s2"))  // `/clear` 换了一个
        let info = try XCTUnwrap(ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true).first)
        XCTAssertEqual(info.sessionIDs, ["console-s1", "console-s2"])
        XCTAssertEqual([info].sessionIDs, ["console-s1", "console-s2"])

        // 这之前的 Mac 不发这个字段：照样解得开，什么都不藏。
        var old = try JSONSerialization.jsonObject(with: RemoteJSON.encode(info)) as! [String: Any]
        old.removeValue(forKey: "sessionIDs")
        let decoded = try RemoteJSON.decode(RemoteConsoleInfo.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.sessionIDs)
        XCTAssertEqual([decoded].sessionIDs, [])
    }

    /// 设备上的历史列表按控制台的会话 ID 藏掉那几行（iOS 的 Code 标签页照 `consoles.sessionIDs` 设 `hiddenSessionIDs`）。
    func test_history_list_hides_the_sessions_a_console_used() async throws {
        let (store, runtime, profile) = fixture()
        runtime.hub(for: profile.id)?.hello(ConsoleBridgeHello(version: "1", session: "console-s1"))
        let consoles = ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true)
        AgentHistoryListCache.shared.removeAll()
        defer { AgentHistoryListCache.shared.removeAll() }
        let source = AgentHistoryFakeSource(tool: .claude, sessions: [
            .init(id: "console-s1", projectID: "console", resumeDirectory: "/srv/nginx-ui", title: "控制台",
                  modifiedAt: Date().addingTimeInterval(-10)),
            .init(id: "mine", projectID: "console", resumeDirectory: "/srv/nginx-ui", title: "我自己的",
                  modifiedAt: Date().addingTimeInterval(-60))])
        let history = AgentHistoryModel(source: source, preferredDirectory: nil, allowsSearch: true,
                                        followsCurrentProject: false)
        await history.start()
        _ = await waitUntil { !history.hasMore && !history.isListing && history.visibleFiles.count == 2 }
        history.hiddenSessionIDs = consoles.sessionIDs
        XCTAssertEqual(history.visibleFiles.map(\.sessionID), ["mine"], "控制台的会话不在列表里重复")
    }

    /// 设备在控制台里看终端：控制台的 shell 不在会话列表里（接管全部终端时不带走），按列表里报的 `terminal` 照样接得进去；
    /// 门禁关了（钩子回 nil）就接不进。这之前的 Mac 不发这个键，设备上解出来是 nil、不出「终端」开关。
    func test_console_terminal_attaches_outside_the_session_list() async throws {
        let legacy = #"{"id":"\#(UUID().uuidString)","name":"a","directory":"/","state":"running","connected":true,"revision":1,"waiting":0}"#
        XCTAssertNil(try JSONDecoder().decode(RemoteConsoleInfo.self, from: Data(legacy.utf8)).terminal)

        let session = TerminalSession()
        await session.connect(using: MockBackend())
        let shell = UUID()
        var allowed = true
        RemoteRegistrySessions.consoleTerminal = { id in allowed && id == shell ? session : nil }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        server.start()
        defer {
            server.stop()
            session.dispose()
        }
        _ = await waitUntil { server.port != nil }
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let connecting = Task { await client.connect() }
        _ = await waitUntil { !server.pairingRequests.isEmpty }
        server.approvePairing(try XCTUnwrap(server.pairingRequests.first?.id))
        await connecting.value
        XCTAssertTrue(server.sessionInfos().isEmpty, "控制台的 shell 不进会话列表")

        let sink = RemoteChannelSink(onOutput: { _ in }, onClosed: { _, _ in })
        _ = try await client.attach(sessionID: shell, size: RemoteGridSize(cols: 80, rows: 24), sink: sink)

        allowed = false
        do {
            _ = try await client.attach(sessionID: shell, size: RemoteGridSize(cols: 80, rows: 24), sink: sink)
            XCTFail("门禁关了不该接得进")
        } catch {}
    }

    /// 真的客户端对真的服务端：设备收到列表、取聊天、发消息、按卡片、答权限；没打开门禁时请求被拒、连接不断。
    func test_client_reads_and_drives_a_console_over_the_link() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        let plan = ConsolePlanCard(planID: "P1", title: "1 项待批准", items: [ConsolePlanItem(key: "pr#1", summary: "合并")])
        let card = try XCTUnwrap(try hub.post(ConsolePost(kind: ConsoleWire.PostKind.planCard, plan: plan), files: []))
        var allowed = true
        RemoteRegistrySessions.consoleCatalog = { ConsoleRemote.catalog(store: store, runtime: runtime, allowed: allowed) }

        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        server.consoleActions = RemoteConsoleActor { request in
            await ConsoleRemote.perform(request, store: store, runtime: runtime, allowed: allowed)
        }
        server.start()
        defer { server.stop() }
        _ = await waitUntil { server.port != nil }
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        let connecting = Task { await client.connect() }
        _ = await waitUntil { !server.pairingRequests.isEmpty }
        server.approvePairing(try XCTUnwrap(server.pairingRequests.first?.id))
        await connecting.value
        XCTAssertTrue(client.supportsConsoles)

        let listed = await waitUntil { client.consoles?.first?.id == profile.id }
        XCTAssertTrue(listed, "列表推到了设备")
        XCTAssertEqual(client.consoles?.first?.waiting, 1)
        hub.hello(ConsoleBridgeHello(version: "1", transport: "uterm", session: "console-s1"))
        let sessions = await waitUntil { client.consoles?.first?.sessionIDs == ["console-s1"] }
        XCTAssertTrue(sessions, "控制台换了会话：列表重推，设备拿到会话 ID（用来在历史列表里藏掉）")

        let history = try await client.performConsoleRequest(RemoteConsoleRequest(action: .history, console: profile.id))
        XCTAssertEqual(history.reset, true)
        XCTAssertEqual(history.items?.last?.plan?.planID, "P1")

        _ = try await client.performConsoleRequest(RemoteConsoleRequest(action: .send, console: profile.id, text: "从手机发的",
                                                                         files: [.init(name: "shot.png", data: Data([0x89, 0x50]))]))
        XCTAssertEqual(hub.items.last?.text, "从手机发的")
        XCTAssertEqual(hub.items.last?.attachments.first?.info.name, "shot.png")
        let moved = await waitUntil { (client.consoles?.first?.revision ?? 0) >= hub.revision }
        XCTAssertTrue(moved, "聊天变了：列表里的版本号跟着推过来")
        let delta = try await client.performConsoleRequest(RemoteConsoleRequest(action: .history, console: profile.id,
                                                                                 since: history.revision))
        XCTAssertEqual(delta.reset, false)
        XCTAssertEqual(delta.items?.map(\.text), ["从手机发的"], "只取变了的")

        _ = try await client.performConsoleRequest(RemoteConsoleRequest(action: .planAction, console: profile.id,
                                                                         item: card.id, key: "pr#1", planAction: "approve"))
        XCTAssertEqual(hub.items.first { $0.id == card.id }?.itemStates?["pr#1"]?.status, ConsoleWire.ItemStatus.approved)
        let attachment = try XCTUnwrap(hub.items.last?.attachments.first?.info.id)
        let fetched = try await client.performConsoleRequest(RemoteConsoleRequest(action: .attachment, console: profile.id,
                                                                                   attachment: attachment))
        XCTAssertEqual(fetched.data, Data([0x89, 0x50]))

        // 设备上的聊天模型（iOS 的控制台页用它）经同一条链路：先整页、再按版本号跟上。
        let chat = ConsoleRemoteChat(consoleID: profile.id, client: client)
        await chat.sync()
        XCTAssertEqual(chat.items.map(\.id), hub.items.map(\.id))
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "收到"), files: [])
        await chat.sync()
        XCTAssertEqual(chat.items.last?.text, "收到")
        XCTAssertEqual(chat.items.count, hub.items.count)

        allowed = false
        do {
            _ = try await client.performConsoleRequest(RemoteConsoleRequest(action: .history, console: profile.id))
            XCTFail("门禁关了应当被拒")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("允许打开本机终端"))
        }
        XCTAssertEqual(client.state, .connected, "被拒不断开连接")
    }

    /// Mac 收了请求却一直不回（App 卡住、回复丢了）：到时限按「没回应」失败，设备上的聊天不再转圈、说明原因；
    /// 连接不断，之后照样能再取。
    func test_a_reply_that_never_comes_ends_the_wait() async throws {
        let (store, runtime, profile) = fixture()
        let hub = try XCTUnwrap(runtime.hub(for: profile.id))
        try hub.post(ConsolePost(kind: ConsoleWire.PostKind.reply, text: "在"), files: [])
        RemoteRegistrySessions.consoleCatalog = { ConsoleRemote.catalog(store: store, runtime: runtime, allowed: true) }
        let server = RemoteHostServer(registry: TerminalSessionRegistry(),
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false)
        var answers = false
        server.consoleActions = RemoteConsoleActor { request in
            while !answers { try? await Task.sleep(for: .milliseconds(20)) }
            return await ConsoleRemote.perform(request, store: store, runtime: runtime, allowed: true)
        }
        server.start()
        defer { server.stop() }
        _ = await waitUntil { server.port != nil }
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        client.consoleReplyLimit = .milliseconds(300)
        let connecting = Task { await client.connect() }
        _ = await waitUntil { !server.pairingRequests.isEmpty }
        server.approvePairing(try XCTUnwrap(server.pairingRequests.first?.id))
        await connecting.value

        let chat = ConsoleRemoteChat(consoleID: profile.id, client: client)
        chat.listed(revision: 1)
        let ended = await waitUntil(3) { !chat.isLoading }
        XCTAssertTrue(ended, "没有回复也不能一直转圈")
        XCTAssertNotNil(chat.error)
        XCTAssertTrue(chat.items.isEmpty)
        XCTAssertEqual(client.state, .connected, "只是这一次没取到，连接不动")

        answers = true
        await chat.sync()
        XCTAssertNil(chat.error)
        XCTAssertEqual(chat.items.map(\.text), ["在"], "再取一次就有了")
        client.disconnect()
    }
}
