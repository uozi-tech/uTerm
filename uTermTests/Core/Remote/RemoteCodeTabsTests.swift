import XCTest
import CryptoKit
@preconcurrency import Network
@testable import uTerm

/// 旧版设备镜像 Code 的那几条消息（63–65）：线格式不变；这一版的 Mac 报空的，请它在终端里继续、新开一律回绝并说明要更新。
@MainActor
final class RemoteCodeTabsTests: XCTestCase {

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func run(_ session: UUID, title: String? = nil, ended: Date? = nil) -> RemoteCodeTabInfo.Run {
        RemoteCodeTabInfo.Run(session: session, tool: AgentHistoryTool.claude.rawValue, directory: "/Users/me/app",
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), sessionID: nil, path: nil,
                              title: title, endedAt: ended)
    }

    private func info(_ id: UUID, runs: [RemoteCodeTabInfo.Run], slot: Int? = nil) -> RemoteCodeTabInfo {
        RemoteCodeTabInfo(id: id, serverID: RemoteConstants.localShellServerID, serverName: "这台 Mac",
                          directory: "/Users/me/app", slot: slot, runs: runs, selectedRun: runs.first?.session,
                          selectedRecord: nil)
    }

    // MARK: - 线上形态

    func test_update_round_trips_and_kind_63_is_declared() throws {
        let session = UUID()
        var tab = info(UUID(), runs: [run(session, title: "修登录页", ended: Date(timeIntervalSince1970: 1_800_000_500))],
                       slot: 2)
        tab.runs[0].sessionID = "abc-123"
        tab.runs[0].path = "/Users/me/.claude/projects/-Users-me-app/abc-123.jsonl"
        tab.selectedRecord = "claude:abc-123"
        let update = RemoteCodeTabsUpdate(tabs: [tab])
        XCTAssertEqual(try RemoteJSON.decode(RemoteCodeTabsUpdate.self, from: RemoteJSON.encode(update)), update)

        XCTAssertEqual(RemoteMessage.Kind.codeTabs.rawValue, 63)
        let message = RemoteMessage(.codeTabs, payload: RemoteJSON.encode(update))
        XCTAssertEqual(try RemoteMessage(decoding: message.encoded()), message)
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.codeTabs))
    }

    private func register(_ id: UUID, in registry: TerminalSessionRegistry) {
        registry.register(TerminalSessionEntry(id: id, serverID: RemoteConstants.localShellServerID,
                                               serverName: "这台 Mac", windowKind: TerminalWindowKind.terminal,
                                               title: "zsh", connectedAt: Date()))
    }

    // MARK: - 端到端（原始手机）

    /// 一个终端、一台被控的 Mac。
    private func makeServer() async -> (server: RemoteHostServer, terminal: UUID) {
        let registry = TerminalSessionRegistry(), terminal = UUID()
        register(terminal, in: registry)
        let server = RemoteHostServer(registry: registry,
                                      identity: RemoteIdentityStore(role: .controllers, storage: RemoteMemoryStorage()),
                                      localName: "测试 Mac", localID: UUID(), advertises: false, localFeatures: RemoteConstants.localFeatures)
        server.start()
        _ = await waitUntil { server.port != nil }
        return (server, terminal)
    }

    private func rawPhone(_ server: RemoteHostServer, features: [String]) async throws -> (link: RemoteLink, inbox: CodeTabInbox) {
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let id = UUID()
        try server.trust(RemotePeer(id: id, name: "原始手机", publicKey: phone.publicKey.rawRepresentation, pairedAt: Date()))
        let inbox = CodeTabInbox()
        let link = RemoteLink(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.port))!,
                                                       using: RemoteLink.parameters()))
        link.setHandlers(onMessage: { inbox.add($0) }, onClose: { _ in })
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        _ = try await link.establish(role: .initiator,
                                     hello: RemoteHello(version: RemoteConstants.protocolVersion, deviceID: id,
                                                        deviceName: "原始手机",
                                                        ephemeralKey: ephemeral.publicKey.rawRepresentation,
                                                        staticKey: phone.publicKey.rawRepresentation, features: features),
                                     staticKey: phone, ephemeralKey: ephemeral)
        link.send(RemoteMessage(.keyConfirm))
        let paired = await waitUntil { !inbox.of(.pairing).isEmpty }
        XCTAssertTrue(paired)
        link.send(RemoteMessage(.subscribeSessions))
        let listed = await waitUntil { !inbox.of(.sessions).isEmpty }
        XCTAssertTrue(listed)
        return (link, inbox)
    }

    private static let base = [RemoteFeature.keyConfirmation, RemoteFeature.programStatus]

    /// 旧版设备据空的 63 把会话都当普通终端；更老的不认得 63，一条都不能发。
    func test_old_phones_get_an_empty_code_list_before_the_sessions() async throws {
        let (server, terminal) = await makeServer()
        defer { server.stop() }
        let older = try await rawPhone(server, features: Self.base)
        defer { older.link.close() }
        let old = try await rawPhone(server, features: Self.base + [RemoteFeature.codeTabs])
        defer { old.link.close() }
        XCTAssertEqual(old.inbox.codeTabs, [[]])
        let kinds = old.inbox.all.map(\.kind).filter { [.codeTabs, .sessions].contains($0) }
        XCTAssertEqual(Array(kinds.prefix(2)), [.codeTabs, .sessions])
        XCTAssertNotNil(old.inbox.firstIndex(ofSessionsListing: terminal))
        XCTAssertTrue(older.inbox.of(.codeTabs).isEmpty)
    }

    /// 旧版设备请 Mac 继续、新开：回绝并说明，连接留着，什么都没开。
    func test_old_phones_are_told_to_update() async throws {
        let (server, terminal) = await makeServer()
        defer { server.stop() }
        let phone = try await rawPhone(server, features: Self.base + [RemoteFeature.codeTabs, RemoteFeature.codeTabActions])
        defer { phone.link.close() }
        for action in [RemoteCodeTabAction.Action.resume, .start, .restart, .moveToTab] {
            let request = RemoteCodeTabAction(action: action, session: terminal, tool: "claude", sessionID: "a", directory: "/tmp")
            phone.link.send(RemoteMessage(.codeTabAction, payload: RemoteJSON.encode(request)))
            func reply() -> RemoteCodeTabActionResult? {
                phone.inbox.of(.codeTabActionResult).compactMap { try? RemoteJSON.decode(RemoteCodeTabActionResult.self, from: $0.payload) }
                    .first { $0.requestID == request.requestID }
            }
            let answered = await waitUntil { reply() != nil }
            XCTAssertTrue(answered)
            XCTAssertNil(reply()?.session)
            XCTAssertFalse(reply()?.error?.isEmpty ?? true)
        }
        XCTAssertEqual(server.registry?.entries.map(\.id), [terminal])
    }
}

/// 原始手机收到的消息（连接队列上写，测试读）。
private final class CodeTabInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [RemoteMessage] = []
    func add(_ m: RemoteMessage) { lock.lock(); messages.append(m); lock.unlock() }
    var all: [RemoteMessage] { lock.lock(); defer { lock.unlock() }; return messages }
    func of(_ kind: RemoteMessage.Kind) -> [RemoteMessage] { all.filter { $0.kind == kind } }

    var codeTabs: [[RemoteCodeTabInfo]] {
        of(.codeTabs).compactMap { try? RemoteJSON.decode(RemoteCodeTabsUpdate.self, from: $0.payload).tabs }
    }

    func index(after start: Int, where match: (RemoteMessage) -> Bool) -> Int? {
        let all = self.all
        guard start < all.count else { return nil }
        return all[start...].firstIndex(where: match)
    }

    func firstIndex(ofSessionsListing id: UUID) -> Int? {
        index(after: 0) { message in
            message.kind == .sessions
                && ((try? RemoteJSON.decode([RemoteSessionInfo].self, from: message.payload))?.contains { $0.id == id } ?? false)
        }
    }
}
