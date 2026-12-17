import XCTest
@testable import uTermMobile

/// Provider 目标的终端、文件在工作区里怎么开：挂不入库的临时主机，不当孤儿收掉、不进归档，没有 Agent 与历史会话；
/// 打不开时说清楚为什么。目录走不出网的假传输，账户、令牌在内存里。
@MainActor
final class ProviderWorkspaceTabsTests: XCTestCase {
    private struct CatalogTransport: ProviderHTTPTransport {
        let body: Data

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            ProviderHTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: body)
        }
    }

    private func directory(_ targets: [[String: Any]]) async throws -> ProviderDirectory {
        let store = ProviderAccountStore(storage: RemoteMemoryStorage())
        let account = ProviderAccount(id: UUID(), baseURL: "https://example.com", name: "Example Fleet",
                                      deviceID: "device-1", addedAt: Date())
        try store.save(account)
        try store.saveKey(ProviderDeviceKeys.generate(preferEnclave: false), for: account.id)
        try store.saveTokens(ProviderTokenPair(
            tokenId: "tok-0", accessToken: "at-0", accessTokenExpiresAt: Date().addingTimeInterval(900),
            refreshToken: "rt-0", refreshTokenExpiresAt: Date().addingTimeInterval(86400), accountName: "me"),
            for: account.id)
        let body = try JSONSerialization.data(withJSONObject: ["revision": "r1", "targets": targets])
        let name = "uTerm.tests.provider-tabs-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let cache = ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-tabs-\(UUID().uuidString)"))
        let directory = ProviderDirectory(store: store, cache: cache, transport: CatalogTransport(body: body),
                                          defaults: UserDefaults(suiteName: name)!, authenticator: nil)
        await directory.refresh()
        return directory
    }

    private static let host: [String: Any] = [
        "id": "box", "kind": "host", "name": "Build box", "privilege": "control", "features": ["terminal", "files"],
        "availability": ["state": "ready"],
    ]

    func testATerminalTabHangsOnATemporaryHostAndOffersNoSSHOnlyEntries() async throws {
        let directory = try await directory([Self.host])
        let row = try XCTUnwrap(directory.sections.first?.rows.first)
        let request = MProviderEntryRequest(hostID: row.hostID, name: row.target.name, entry: .terminal)
        let term = ProviderWorkspaceTabs.terminal(request, directory: directory)
        XCTAssertEqual(term.host.id, row.hostID)
        XCTAssertNil(term.host.modelContext, "临时主机不入库")
        XCTAssertEqual(term.hostName, "Build box")
        XCTAssertTrue(term.isProvider)
        XCTAssertFalse(term.offersAgent, "Agent 的 run_command 要 SSH")
        XCTAssertFalse(term.offersClaudeHistory)

        let workspace = MobileWorkspace()
        workspace.open(.terminal(term))
        let files = ProviderWorkspaceTabs.files(MProviderEntryRequest(hostID: row.hostID, name: row.target.name,
                                                                      entry: .files), directory: directory)
        workspace.open(.files(files))
        // 主机列表里没有它：不是被删的主机，不能收掉。
        XCTAssertTrue(workspace.tabsOnSavedHosts.isEmpty)
        XCTAssertEqual(workspace.existing(providerFiles: row.hostID)?.id, files.id)
        // 不跨启动恢复。
        XCTAssertTrue(workspace.terminalTabArchive(showsWorkspace: true).isEmpty)
        workspace.tabs.forEach { $0.shutdown() }
    }

    func testATerminalOfAMissingTargetFailsWithTheReason() async throws {
        let directory = try await directory([])
        let request = MProviderEntryRequest(hostID: ProviderHostID.make(base: "https://example.com", targetID: "gone"),
                                            name: "Gone", entry: .terminal)
        let term = ProviderWorkspaceTabs.terminal(request, directory: directory)
        term.controller.start(profile: term.host, container: try MobileFixtures.modelContainer(seed: .smoke), relay: HostKeyChallengeRelay())
        for _ in 0..<200 where term.controller.state == .connecting {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(term.controller.state, .failed(ProviderCopy.stopped(.targetGone)))
        term.controller.close()
    }

    func testFilesOfAReadOnlyTargetBrowseThroughTheGivenOpener() async throws {
        let fake = MobileFakeSFTPProvider(tree: MobileFakeSFTPTree(directories: ["/home/me": []], home: "/home/me"))
        var opened = 0
        let controller = MobileSFTPController(provider: UUID(), readOnly: true) {
            opened += 1
            return fake
        }
        controller.startProvider()
        for _ in 0..<200 where controller.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, .connected)
        XCTAssertEqual(controller.path, "/home/me")
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(controller.browser.isReadOnly)
        controller.close()
    }

    func testOpeningAnEntryShowsTheWorkspace() async throws {
        let store = MobileStore()
        let request = MProviderEntryRequest(hostID: UUID(), name: "Build box", entry: .files)
        store.openProviderEntry { request }
        for _ in 0..<200 where store.providerEntry == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.providerEntry, request)
        XCTAssertTrue(store.showWorkspace)

        let declined = MobileStore()
        declined.openProviderEntry { nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(declined.providerEntry, "本机验证没通过：什么都不打开")
        XCTAssertFalse(declined.showWorkspace)
    }
}
