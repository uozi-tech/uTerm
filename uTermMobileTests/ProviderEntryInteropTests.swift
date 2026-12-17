import Foundation
import XCTest
@testable import uTermMobile

/// iOS 的 Provider 终端标签、文件标签对着参考 Provider（`provider-testserver/`）真连：授权、取目录，连上、收发、掐断后接回，
/// 文件列出主目录。模拟器和本机共用回环，参考 Provider 摆在 127.0.0.1 上就行。
///
/// 默认跳过。配置同 Mac 的 `ProviderEntryInteropTests`：`TEST_RUNNER_UTERM_PROVIDER_E2E` 交来
/// `{"mode": "…", "base": "http://127.0.0.1:…"}`，Provider 开着 `-auto-approve`；掐断用它的测试控制口。
@MainActor
final class ProviderEntryInteropTests: XCTestCase {
    private struct Config: Decodable {
        var mode: String
        var base: String
    }

    private var base = ""

    private func makeDirectory() async throws -> ProviderDirectory {
        let raw = ProcessInfo.processInfo.environment["UTERM_PROVIDER_E2E"] ?? ""
        try XCTSkipIf(raw.isEmpty, "没有在跑的参考 Provider（UTERM_PROVIDER_E2E）")
        let config = try JSONDecoder().decode(Config.self, from: Data(raw.utf8))
        base = config.base
        let endpoint = try XCTUnwrap(ProviderEndpoint(config.base, allowsLoopbackHTTP: true), config.base)
        let suite = "uTerm.tests.provider-entry-e2e-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let directory = ProviderDirectory(
            store: ProviderAccountStore(storage: RemoteMemoryStorage()),
            cache: ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("provider-entry-e2e-\(UUID().uuidString)")),
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), authenticator: nil)
        try await directory.finish(try await directory.begin(endpoint: endpoint))
        print("entry-e2e (iOS): mode \(config.mode)")
        return directory
    }

    private func request(_ id: String, _ entry: ProviderEntryPoint,
                         in directory: ProviderDirectory) throws -> MProviderEntryRequest {
        let row = try XCTUnwrap(directory.sections.first?.rows.first { $0.target.id == id }, "目录里应当有「\(id)」")
        return MProviderEntryRequest(hostID: row.hostID, name: row.target.name, entry: entry,
                                     readOnly: row.target.isReadOnly)
    }

    func testTerminalTabConnectsEchoesAndReattachesAfterADrop() async throws {
        let directory = try await makeDirectory()
        let term = ProviderWorkspaceTabs.terminal(try request("shell", .terminal, in: directory), directory: directory)
        term.controller.start(profile: term.host, container: try MobileFixtures.modelContainer(seed: .smoke),
                              relay: HostKeyChallengeRelay())
        try await waitUntil("连上", seconds: 20) { term.controller.state == .connected }

        term.controller.write(Data("echo before-$((40+2))\r".utf8))
        try await waitForScreen(term) { $0.contains("before-42") }

        try await drop("terminal")
        try await waitUntil("出现重连") { term.controller.isReconnecting }
        try await waitUntil("接回", seconds: 20) { !term.controller.isReconnecting }
        XCTAssertEqual(term.controller.state, .connected)
        term.controller.write(Data("echo after-$((1+1))\r".utf8))
        try await waitForScreen(term) { $0.contains("after-2") }
        XCTAssertEqual(screenText(term).components(separatedBy: "before-42").count - 1, 1, "接回后之前的输出不重复")
        term.controller.close()
    }

    func testFilesTabListsTheHomeDirectory() async throws {
        let directory = try await makeDirectory()
        let files = ProviderWorkspaceTabs.files(try request("shell", .files, in: directory), directory: directory)
        files.controller.startProvider()
        try await waitUntil("列出主目录", seconds: 20) { files.controller.state == .connected }
        XCTAssertFalse(files.controller.path.isEmpty)
        files.controller.close()
    }

    // MARK: - 工具

    private func screenText(_ term: TermTab) -> String {
        term.controller.terminal.shadow.readScreen { size, rowText in
            (0..<size.totalRows).compactMap(rowText).joined(separator: "\n")
        }
    }

    private func waitForScreen(_ term: TermTab, _ condition: (String) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(screenText(term)) {
            guard Date() < deadline else { return XCTFail("屏幕上没等到，收到的是：\(screenText(term).suffix(600))") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ what: String, seconds: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("没等到：\(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func drop(_ channel: String) async throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/test/drop/" + channel)))
        request.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: request)
    }
}
