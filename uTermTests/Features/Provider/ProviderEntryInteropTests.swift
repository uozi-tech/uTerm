import Foundation
import XCTest
@testable import uTerm

/// 界面这一层对着参考 Provider（`provider-testserver/`）真连一遍：真的 `ProviderDirectory`（隔离的账户存储）走完设备授权、
/// 取目录，再经终端窗格（`PaneModel.connect(provider:)`）与文件窗口的模型（`ProviderFilesWindowModel`）用目标。
///
/// 默认跳过。配置同 `ProviderChannelInteropTests`：`TEST_RUNNER_UTERM_PROVIDER_E2E` 交来
/// `{"mode": "…", "base": "http://127.0.0.1:…"}`，Provider 开着 `-auto-approve`。掐断连接用参考 Provider 的测试控制口
/// （`POST <base>/test/drop/<通道>`、`GET <base>/test/terminals`，见它的 README）。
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
        let authorization = try await directory.begin(endpoint: endpoint)
        try await directory.finish(authorization)
        print("entry-e2e: mode \(config.mode)")
        return directory
    }

    private func row(_ id: String, in directory: ProviderDirectory) throws -> ProviderDirectory.Row {
        try XCTUnwrap(directory.sections.first?.rows.first { $0.target.id == id }, "参考 Provider 的目录里应当有「\(id)」")
    }

    // MARK: - 终端

    func testTerminalPaneEchoesSurvivesADropAndEnds() async throws {
        let directory = try await makeDirectory()
        let shell = try row("shell", in: directory)
        XCTAssertEqual(shell.primaryEntry, .terminal, "没有画面的目标：点卡片开终端")
        let registry = TerminalSessionRegistry()
        let pane = PaneModel(serverProfileID: shell.hostID, tabTitle: shell.target.name)
        pane.registrar = TerminalSessionRegistrar(registry: registry, windowID: UUID(),
                                                  windowKind: TerminalWindowKind.terminal)
        await pane.connect(provider: directory)
        XCTAssertEqual(pane.session.connectionState, .connected)
        XCTAssertEqual(registry.entries.map(\.serverID), [shell.hostID], "命令行按主机编号等会话")

        try await type("echo before-$((40+2))", into: pane)
        try await waitForScreen(pane) { $0.contains("before-42") }

        // 掐断：提示出现、又消失，终端是同一个，断开期间的输出补上，之前的不重复。
        let terminal = try XCTUnwrap((pane.session.backend as? ProviderTerminalBackend)?.terminal)
        try await type("sleep 1; echo during-$((3+4))", into: pane)
        let dropped = try await drop("terminal")
        XCTAssertGreaterThanOrEqual(dropped, 1)
        try await waitUntil("出现重连提示") { pane.reconnect.isReconnecting }
        try await waitUntil("重连提示消失", seconds: 20) { !pane.reconnect.isReconnecting }
        XCTAssertNil(pane.reconnect.attention)
        XCTAssertEqual((pane.session.backend as? ProviderTerminalBackend)?.terminal, terminal)
        try await waitForScreen(pane) { $0.contains("during-7") }
        try await type("echo after-$((1+1))", into: pane)
        try await waitForScreen(pane) { $0.contains("after-2") }
        let screen = screenText(pane)
        XCTAssertEqual(screen.components(separatedBy: "before-42").count - 1, 1, "接回后之前的输出不重复：\(screen)")
        XCTAssertEqual(pane.session.connectionState, .connected)

        // shell 退出：窗格进入结束态，注销。
        try await type("exit", into: pane)
        try await waitUntil("终端结束", seconds: 15) { pane.session.connectionState == .disconnected }
        XCTAssertEqual(registry.entries, [])
        pane.dispose()
    }

    func testClosingThePaneEndsTheTerminalOnTheProvider() async throws {
        let directory = try await makeDirectory()
        let shell = try row("shell", in: directory)
        let pane = PaneModel(serverProfileID: shell.hostID, tabTitle: shell.target.name)
        await pane.connect(provider: directory)
        XCTAssertEqual(pane.session.connectionState, .connected)
        let terminal = try XCTUnwrap((pane.session.backend as? ProviderTerminalBackend)?.terminal)
        let before = try await terminals()
        XCTAssertTrue(before.contains(terminal))

        pane.dispose()
        try await waitUntil("服务端收掉这个终端", seconds: 15) {
            !((try? await self.terminals()) ?? [terminal]).contains(terminal)
        }
    }

    // MARK: - 文件

    func testFilesWindowBrowsesReconnectsInPlaceAndSaysReadOnly() async throws {
        let directory = try await makeDirectory()
        let shell = try row("shell", in: directory)
        let model = ProviderFilesWindowModel(hostID: shell.hostID, directory: directory)
        await model.start()
        let browser = model.browser
        XCTAssertEqual(browser.state, .browsing)
        let home = browser.currentPath
        XCTAssertFalse(home.isEmpty)

        let name = "uterm-entry-e2e-\(UUID().uuidString.prefix(8))"
        await browser.makeDirectory(name: name)
        XCTAssertNil(browser.transientError)
        let folder = try XCTUnwrap(browser.entries.first { $0.name == name }, "新建的文件夹应当列出来")
        await browser.navigate(into: folder)
        XCTAssertEqual(browser.currentPath, RemotePath.join(home, name))
        await browser.makeDirectory(name: "inner")

        // 掐断文件通道：下一次列目录自己重连，留在原来的目录。
        let dropped = try await drop("files")
        XCTAssertGreaterThanOrEqual(dropped, 1)
        await browser.refresh()
        XCTAssertEqual(browser.state, .browsing)
        XCTAssertEqual(browser.currentPath, RemotePath.join(home, name))
        XCTAssertEqual(browser.entries.map(\.name), ["inner"])

        // 收拾：删掉建的目录。
        await browser.navigateUp()
        if let created = browser.entries.first(where: { $0.name == name }) {
            await browser.delete(entry: created)
        }
        XCTAssertFalse(browser.entries.contains { $0.name == name })
        model.dispose()

        // 只读的目标：照样能列，改动被拒时直说只读。
        let readonly = try row("readonly", in: directory)
        XCTAssertEqual(readonly.primaryEntry, .files)
        let viewer = ProviderFilesWindowModel(hostID: readonly.hostID, directory: directory)
        await viewer.start()
        XCTAssertEqual(viewer.browser.state, .browsing)
        XCTAssertTrue(viewer.browser.isReadOnly)
        await viewer.browser.makeDirectory(name: "must-not-exist-\(UUID().uuidString.prefix(6))")
        XCTAssertTrue(viewer.browser.transientError?.contains("这个目标是只读的。") == true,
                      viewer.browser.transientError ?? "没有报错")
        viewer.dispose()
    }

    // MARK: - 工具

    private func type(_ line: String, into pane: PaneModel) async throws {
        try await pane.session.injectInput(line, appendEnter: true)
    }

    private func screenText(_ pane: PaneModel) -> String {
        pane.session.shadow.readScreen { size, rowText in
            (0..<size.totalRows).compactMap(rowText).joined(separator: "\n")
        }
    }

    private func waitForScreen(_ pane: PaneModel, _ condition: (String) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(screenText(pane)) {
            guard Date() < deadline else { return XCTFail("屏幕上没等到，收到的是：\(screenText(pane).suffix(600))") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ what: String, seconds: TimeInterval = 10,
                           _ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while await !condition() {
            guard Date() < deadline else { return XCTFail("没等到：\(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// 参考 Provider 的测试控制口：以 1011 掐断某种通道此刻开着的连接。
    private func drop(_ channel: String) async throws -> Int {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/test/drop/" + channel)))
        request.httpMethod = "POST"
        let (data, _) = try await URLSession.shared.data(for: request)
        struct Dropped: Decodable { var dropped: Int }
        return try JSONDecoder().decode(Dropped.self, from: data).dropped
    }

    private func terminals() async throws -> [String] {
        let (data, _) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: base + "/test/terminals")))
        struct Listed: Decodable { var terminals: [String] }
        return try JSONDecoder().decode(Listed.self, from: data).terminals
    }
}
