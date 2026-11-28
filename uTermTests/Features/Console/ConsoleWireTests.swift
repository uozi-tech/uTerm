import Foundation
import XCTest
@testable import uTerm

/// 控制台聊天的线格式与纯规则：字段名是和 `scripts/uterm-console-bridge` 的约定，改名会让桥接静默失效。
final class ConsoleWireTests: XCTestCase {

    /// 桥接发来的 JSON（`scripts/uterm-console-bridge` 的 `UTermTransport.request` 拼的形状）要解得开。
    func testDecodesTheBridgeRequestShape() throws {
        let json = #"""
        {"action":"console-post","console":{"console":"6F1C2A2E-0000-4000-8000-000000000001",
         "post":{"kind":"plan_card","text":"Triage","plan":{"planID":"20261127T1500Z","title":"Triage",
         "items":[{"key":"pr#123","summary":"merge","draft":"Thanks!"},{"key":"ghsa:GHSA-xxxx","summary":"x","contested":true}]}}}}
        """#
        let request = try ControlProtocol.decodeRequest(Data(json.utf8))
        XCTAssertEqual(request.action, .consolePost)
        let post = try XCTUnwrap(request.console?.post)
        XCTAssertEqual(post.kind, ConsoleWire.PostKind.planCard)
        XCTAssertEqual(post.plan?.items.map(\.key), ["pr#123", "ghsa:GHSA-xxxx"])
        XCTAssertEqual(post.plan?.items.last?.contested, true)

        let poll = try ControlProtocol.decodeRequest(Data(
            #"{"action":"console-poll","console":{"console":"x","cursor":3,"waitSeconds":25}}"#.utf8))
        XCTAssertEqual(poll.console?.cursor, 3)
        XCTAssertEqual(poll.console?.waitSeconds, 25)

        let hello = try ControlProtocol.decodeRequest(Data(
            #"{"action":"console-hello","console":{"console":"x","hello":{"version":"2","pid":42,"transport":"uterm","digest":"0123456789abcdef"}}}"#.utf8))
        XCTAssertEqual(hello.console?.hello?.digest, "0123456789abcdef")
        let legacyHello = try ControlProtocol.decodeRequest(Data(
            #"{"action":"console-hello","console":{"console":"x","hello":{"version":"1","transport":"uterm"}}}"#.utf8))
        XCTAssertNil(legacyHello.console?.hello?.digest)
    }

    /// 响应的键名就是桥接读的那些（`events` / `cursor` / `attachment`，事件里 `messageID` 等）。
    func testEncodesTheKeysTheBridgeReads() throws {
        var response = ControlResponse.success(id: nil, message: "ok")
        response.console = ConsoleWireResponse(events: [
            ConsoleEvent(seq: 2, kind: ConsoleWire.EventKind.planAction, messageID: "m", planID: "p", itemKey: "pr#1",
                         action: "approve", actionID: "a"),
        ], cursor: 2)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encode(response)) as? [String: Any])
        let console = try XCTUnwrap(object["console"] as? [String: Any])
        XCTAssertEqual(console["cursor"] as? Int, 2)
        let event = try XCTUnwrap((console["events"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(event.keys), ["seq", "kind", "messageID", "planID", "itemKey", "action", "actionID"])
    }

    /// 多选：桥接发来的卡片里每项的 `options`（`id` / `label` / `detail` / `recommended`）、`card_update` 的 `option`
    /// 都解得开；按下的选项在事件的 `option` 里。
    func testPlanOptionsUseTheKeysOfTheBridge() throws {
        let post = Data("""
        {"kind": "plan_card", "plan": {"planID": "p", "title": "t", "items": [{"key": "probe_config", "summary": "s",
          "options": [{"id": "hide", "label": "隐藏", "detail": "只读看不到", "recommended": true},
                      {"id": "keep", "label": "保持"}]}]},
         "update": {"planID": "p", "itemKey": "probe_config", "status": "approved", "option": "keep"}}
        """.utf8)
        let decoded = try JSONDecoder().decode(ConsolePost.self, from: post)
        XCTAssertEqual(decoded.plan?.items.first?.options, [
            ConsolePlanOption(id: "hide", label: "隐藏", detail: "只读看不到", recommended: true),
            ConsolePlanOption(id: "keep", label: "保持"),
        ])
        XCTAssertEqual(decoded.update?.option, "keep")

        let event = ConsoleEvent(seq: 3, kind: ConsoleWire.EventKind.planAction, messageID: "m", planID: "p",
                                 itemKey: "probe_config", action: "choose", option: "hide", actionID: "a")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        XCTAssertEqual(object["option"] as? String, "hide")
        XCTAssertEqual(ConsoleWire.PlanAction(rawValue: "choose"), .choose)
    }

    func testConsoleActionsAreTheirOwnGroupAndLongLived() {
        let actions: [ControlAction] = [.consoleHello, .consolePoll, .consolePost, .consoleFetch]
        XCTAssertEqual(actions.map(\.rawValue), ["console-hello", "console-poll", "console-post", "console-fetch"])
        for action in actions {
            XCTAssertEqual(action.group, .console)
            XCTAssertFalse(action.requiresMutation)
        }
        XCTAssertTrue(ControlProtocol.occupiesLongLivedSlot(.consolePoll), "长轮询不能占 run / ping 的名额")
        XCTAssertFalse(ControlProtocol.occupiesLongLivedSlot(.consoleHello))
    }

    func testConsoleSocketIsSeparateFromTheControlSocket() {
        XCTAssertNotEqual(ControlProtocol.consoleSocketURL, ControlProtocol.socketURL)
        XCTAssertTrue(ControlProtocol.fitsInSunPath(ControlProtocol.consoleSocketURL))
    }

    func testPermissionRequestIDs() {
        XCTAssertTrue(ConsoleWire.isPermissionRequestID("abcde"))
        XCTAssertFalse(ConsoleWire.isPermissionRequestID("abcdl"), "Claude Code 的请求号不含 l")
        XCTAssertFalse(ConsoleWire.isPermissionRequestID("abcd"))
        XCTAssertFalse(ConsoleWire.isPermissionRequestID("ABCDE"))
        XCTAssertFalse(ConsoleWire.isPermissionRequestID("abcdé"))
    }

    func testPlanItemKeys() {
        for key in ["pr#123", "issue#120", "ghsa:GHSA-xxxx-xxxx-xxxx", "plugin:p_demo123", "renovate#119"] {
            XCTAssertTrue(ConsoleWire.isPlanItemKey(key), key)
        }
        for key in ["", "pr 123", "pr#1\nrm -rf", "键"] {
            XCTAssertFalse(ConsoleWire.isPlanItemKey(key), key)
        }
    }

    func testSafeNameMatchesTheBridge() {
        XCTAssertEqual(ConsoleWire.safeName("../a<b>[c];d.png"), "a_b__c__d.png")
        XCTAssertEqual(ConsoleWire.safeName(".."), "file")
        XCTAssertEqual(ConsoleWire.safeName("line\nbreak.txt"), "line_break.txt")
        let long = ConsoleWire.safeName(String(repeating: "长", count: 400) + ".png")
        XCTAssertLessThanOrEqual(long.utf8.count, 180, "按字节截：APFS 文件名上限 255 字节")
        XCTAssertTrue(long.hasSuffix(".png"))
    }

    func testOnlyRasterImagesAreImages() {
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: "a.PNG")), ConsoleWire.AttachmentKind.image)
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: "image/svg+xml"), ConsoleWire.AttachmentKind.file, "SVG 能带脚本，不当图片画")
        XCTAssertEqual(ConsoleWire.attachmentKind(forMime: ConsoleWire.mimeType(forName: "log.txt")), ConsoleWire.AttachmentKind.file)
    }
}

final class ConsoleLaunchCommandTests: XCTestCase {
    private let config = "/Users/me/.claude/channels/uterm/x/mcp.json"

    func testCommandLoadsOnlyTheBridgeChannel() throws {
        let profile = ConsoleProfile(name: "demo", directory: "/Users/me/Work/demo app",
                                     startPrompt: "/triage", model: "opus")
        let command = try ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config).get()
        XCTAssertEqual(command,
                       "cd -- '/Users/me/Work/demo app' && claude --strict-mcp-config --mcp-config '\(config)'"
                       + " --dangerously-load-development-channels server:uterm-console --model opus -- '/triage'")
    }

    func testRegistersADormantLocalEntryBeforeLaunching() throws {
        let profile = ConsoleProfile(name: "demo", directory: "/Users/me/Work/demo app", startPrompt: "/triage")
        let bridge = "/Applications/uTerm.app/Contents/Resources/uterm-console-bridge"
        let command = try ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config, bridgePath: bridge).get()
        XCTAssertEqual(command,
                       "cd -- '/Users/me/Work/demo app' && { claude mcp remove --scope local uterm-console >/dev/null 2>&1;"
                       + " claude mcp add-json --scope local uterm-console"
                       + " '{\"args\":[\"--dormant\"],\"command\":\"\(bridge)\",\"type\":\"stdio\"}' >/dev/null 2>&1; true; }"
                       + " && claude --strict-mcp-config --mcp-config '\(config)'"
                       + " --dangerously-load-development-channels server:uterm-console -- '/triage'")
        // 桥接路径里的单引号照样引起来；相对路径不收。
        XCTAssertTrue(try ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config, bridgePath: "/A's/bridge").get()
            .contains("\"command\":\"/A'\\''s/bridge\""))
        XCTAssertEqual(ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config, bridgePath: "bridge"),
                       .failure(.configPath))
    }

    /// 老版本存过 `remoteControl`（带 Claude Code 的 `--remote-control`）的控制台照样解得开，启动命令里不再带它。
    func testOldRemoteControlKeyIsIgnored() throws {
        let old = try JSONDecoder().decode(ConsoleProfile.self, from: Data(
            #"{"id":"\#(UUID())","name":"x","directory":"/a","startPrompt":"/triage","remoteControl":true}"#.utf8))
        XCTAssertFalse(try ConsoleLaunchCommand.make(profile: old, mcpConfigPath: config).get().contains("--remote-control"))
    }

    func testPromptIsQuotedAndOptional() throws {
        var profile = ConsoleProfile(name: "x", directory: "/tmp/p", startPrompt: "it's ok")
        XCTAssertTrue(try ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config).get()
            .hasSuffix("server:uterm-console -- 'it'\\''s ok'"))
        profile.startPrompt = "  "
        XCTAssertTrue(try ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config).get()
            .hasSuffix("server:uterm-console"))
    }

    func testRejectsAnythingThatCouldInjectACommand() {
        func failure(_ profile: ConsoleProfile) -> ConsoleLaunchCommand.Failure? {
            if case .failure(let failure) = ConsoleLaunchCommand.make(profile: profile, mcpConfigPath: config) { return failure }
            return nil
        }
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "relative")), .directory)
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "/a\nb")), .directory)
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "/a", startPrompt: "hi\n; rm -rf ~")), .startPrompt)
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "/a", startPrompt: "--dangerously-skip-permissions")),
                       .startPrompt)
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "/a", model: "opus; ls")), .model)
        XCTAssertEqual(failure(ConsoleProfile(name: "x", directory: "/a", startPrompt: String(repeating: "x", count: 5000))),
                       .tooLong)
        XCTAssertEqual(
            ConsoleLaunchCommand.make(profile: ConsoleProfile(name: "x", directory: "/a"), mcpConfigPath: "rel.json"),
            .failure(.configPath))
    }

    func testMCPConfigRegistersTheBridgeWithItsEnvironment() throws {
        let id = UUID()
        let data = ConsoleLaunchCommand.mcpConfig(bridgePath: "/Applications/uTerm.app/Contents/Resources/uterm-console-bridge",
                                                  consoleID: id, socketPath: "/s/console.sock", inboxPath: "/i/inbox")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        XCTAssertEqual(Array(servers.keys), [ConsoleLaunchCommand.serverName])
        let server = try XCTUnwrap(servers[ConsoleLaunchCommand.serverName] as? [String: Any])
        XCTAssertEqual(server["type"] as? String, "stdio")
        XCTAssertEqual(server["command"] as? String, "/Applications/uTerm.app/Contents/Resources/uterm-console-bridge")
        let env = try XCTUnwrap(server["env"] as? [String: String])
        XCTAssertEqual(env, ["UTERM_CONSOLE_ID": id.uuidString, "UTERM_CONSOLE_SOCKET": "/s/console.sock",
                             "UTERM_CONSOLE_INBOX": "/i/inbox", "UTERM_CONSOLE_TRANSPORT": "uterm"])
    }

    @MainActor
    func testProfilesPersistInDefaults() throws {
        let suite = "console-profile-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ConsoleProfileStore(defaults: defaults)
        let profile = ConsoleProfile(name: "a", directory: "/a", startPrompt: "/go")
        store.upsert(profile)
        var renamed = profile
        renamed.name = "b"
        store.upsert(renamed)
        XCTAssertEqual(ConsoleProfileStore(defaults: defaults).profiles, [renamed])
        store.remove(profile.id)
        XCTAssertEqual(ConsoleProfileStore(defaults: defaults).profiles, [])
    }
}

final class ConsoleInboxTests: XCTestCase {
    private func message(_ seq: Int64) -> ConsoleEvent { ConsoleEvent(seq: seq, kind: ConsoleWire.EventKind.message) }

    func testAcknowledgeDropsDeliveredEvents() {
        var inbox = ConsoleInbox()
        inbox.enqueue(message)
        inbox.enqueue(message)
        inbox.enqueue(message)
        XCTAssertEqual(inbox.events(after: 0).map(\.seq), [1, 2, 3])
        XCTAssertEqual(inbox.acknowledge(through: 2).map(\.seq), [1, 2])
        XCTAssertEqual(inbox.events(after: 0).map(\.seq), [3])
        XCTAssertEqual(inbox.events(after: 3), [])
    }

    /// 桥接重启后从 0 问：没确认的照交。App 换了聊天记录（序号回到小数）时桥接带来的大序号当 0。
    func testCursorNormalization() {
        var inbox = ConsoleInbox()
        inbox.enqueue(message)
        XCTAssertEqual(inbox.normalizedCursor(0), 0)
        XCTAssertEqual(inbox.normalizedCursor(1), 1)
        XCTAssertEqual(inbox.normalizedCursor(99), 0)
        XCTAssertEqual(inbox.normalizedCursor(-5), 0)
    }

    func testCapacityDropsTheOldest() {
        var inbox = ConsoleInbox()
        for _ in 0..<(ConsoleInbox.capacity + 3) { inbox.enqueue(message) }
        XCTAssertEqual(inbox.pending.count, ConsoleInbox.capacity)
        XCTAssertEqual(inbox.pending.first?.seq, 4)
    }
}
