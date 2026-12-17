import AppKit
import SwiftUI
import XCTest
@testable import uTerm

/// 目标给哪些入口（屏幕、终端、文件）、点卡片开哪一个，以及终端标签与文件浏览器怎么接到目标上。
@MainActor
final class ProviderEntryTests: XCTestCase {
    private static func target(_ id: String, kind: String = "mac", privilege: String = "control",
                               features: [String], ready: Bool = true) -> ProviderTarget {
        ProviderTarget(id: id, kind: kind, name: id, privilege: privilege, features: features,
                       availability: ready ? .ready : .init(state: "unavailable", code: "offline"))
    }

    private nonisolated static func json(_ id: String, kind: String = "mac", privilege: String = "control",
                                         features: [String], ready: Bool = true) -> [String: Any] {
        ["id": id, "kind": kind, "name": id, "privilege": privilege, "features": features,
         "availability": ready ? ["state": "ready"] : ["state": "unavailable", "code": "offline"]]
    }

    private func directory(_ targets: [[String: Any]]) async throws -> ProviderDirectory {
        let (store, _) = try ProviderTestFixture.authorizedStore()
        let catalog = ProviderFakeTransport.json(200, ["revision": "r1", "targets": targets])
        let name = "uTerm.tests.provider-entry-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let directory = ProviderDirectory(
            store: store,
            cache: ProviderCatalogCache(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("provider-entry-\(UUID().uuidString)")),
            transport: ProviderFakeTransport { _, _ in catalog }, defaults: UserDefaults(suiteName: name)!,
            authenticator: nil)
        await directory.refresh()
        return directory
    }

    // MARK: - 入口

    func testEntriesFollowFeaturesNotKind() {
        XCTAssertEqual(Self.target("a", features: ["screen", "pointer", "terminal", "files", "exec"]).entryPoints,
                       [.screen, .terminal, .files])
        XCTAssertEqual(Self.target("h", kind: "host", features: ["terminal", "files", "exec"]).entryPoints,
                       [.terminal, .files])
        // 不认识的种类：画面不知道怎么操作，不给；终端、文件照给。
        XCTAssertEqual(Self.target("t", kind: "toaster", features: ["screen", "files"]).entryPoints, [.files])
        XCTAssertEqual(Self.target("t", kind: "toaster", features: ["screen"]).entryPoints, [])
        // 只能看的目标列错了终端也不开；文件照开（只读）。
        XCTAssertEqual(Self.target("v", kind: "host", privilege: "view", features: ["terminal", "files"]).entryPoints,
                       [.files])
        // 只有命令通道：没有可以给人点的入口。
        XCTAssertEqual(Self.target("e", kind: "host", features: ["exec"]).entryPoints, [])
    }

    func testCardOpensTheFirstEntryAndOffersTerminalAndFilesAsButtons() async throws {
        let directory = try await directory([
            Self.json("desk", features: ["screen", "pointer", "terminal", "files"]),
            Self.json("box", kind: "host", features: ["terminal", "files"]),
            Self.json("store", kind: "host", privilege: "view", features: ["files"]),
            Self.json("new", kind: "toaster", features: ["files"]),
            Self.json("down", kind: "host", features: ["terminal"], ready: false),
            Self.json("old", kind: "toaster", features: ["screen"]),
        ])
        let rows = try XCTUnwrap(directory.sections.first?.rows)
        func row(_ id: String) throws -> ProviderDirectory.Row { try XCTUnwrap(rows.first { $0.target.id == id }) }

        XCTAssertEqual(try row("desk").primaryEntry, .screen)
        XCTAssertEqual(try row("desk").quickEntries, [.terminal, .files])
        XCTAssertEqual(try row("box").primaryEntry, .terminal)
        XCTAssertEqual(try row("store").primaryEntry, .files)
        XCTAssertEqual(try row("store").quickEntries, [.files])
        XCTAssertEqual(try row("store").status, ProviderCopy.readOnly)
        XCTAssertTrue(try row("store").cardCaption?.contains(ProviderCopy.readOnly) == true)
        XCTAssertEqual(try row("new").primaryEntry, .files)
        XCTAssertNotEqual(try row("new").status, ProviderCopy.needsNewerApp)
        // 不可用的：什么入口都没有，卡片上是原因。
        XCTAssertFalse(try row("down").canOpen)
        XCTAssertEqual(try row("down").entryPoints, [])
        XCTAssertEqual(try row("old").status, ProviderCopy.needsNewerApp)
        XCTAssertFalse(try row("old").canOpen)
    }

    func testHostIDsOfTargetsAreToldApartFromSavedHosts() async throws {
        let directory = try await directory([Self.json("box", kind: "host", features: ["terminal"])])
        let row = try XCTUnwrap(directory.sections.first?.rows.first)
        XCTAssertTrue(ProviderHostID.isProviderTarget(row.hostID))
        XCTAssertEqual(directory.row(hostID: row.hostID)?.id, row.id)
        for _ in 0..<64 { XCTAssertFalse(ProviderHostID.isProviderTarget(UUID())) }
    }

    func testOpeningByHostIDSaysWhyItCannot() async throws {
        let directory = try await directory([
            Self.json("box", kind: "host", features: ["terminal"]),
            Self.json("store", kind: "host", privilege: "view", features: ["files"]),
            Self.json("down", kind: "host", features: ["terminal"], ready: false),
        ])
        let rows = try XCTUnwrap(directory.sections.first?.rows)
        let box = try XCTUnwrap(rows.first { $0.target.id == "box" })
        let store = try XCTUnwrap(rows.first { $0.target.id == "store" })
        let down = try XCTUnwrap(rows.first { $0.target.id == "down" })

        XCTAssertNoThrow(try directory.terminalBackend(hostID: box.hostID))
        XCTAssertThrowsError(try directory.terminalBackend(hostID: store.hostID)) {
            XCTAssertEqual($0 as? ProviderEntryError, .notOffered(.terminal))
        }
        XCTAssertThrowsError(try directory.terminalBackend(hostID: down.hostID)) {
            XCTAssertEqual($0 as? ProviderEntryError, .unavailable(status: down.status))
        }
        XCTAssertThrowsError(try directory.terminalBackend(hostID: ProviderHostID.make(base: "x", targetID: "y"))) {
            XCTAssertEqual($0 as? ProviderEntryError, .targetGone)
            XCTAssertTrue(SSHTransportFailure.isPermanentConnectFailure($0), "目标没了不自动重试")
        }
    }

    // MARK: - 终端标签

    /// 终端窗口里的 Provider 标签就是 SSH 那一边的窗格：分屏开出来的新格连同一个目标、同一个名字。
    func testSplittingAProviderTabOpensAnotherTerminalOnTheSameTarget() {
        let hostID = ProviderHostID.make(base: "https://provider.example.com", targetID: "box")
        let workspace = WorkspaceModel()
        workspace.openServer(profileID: hostID, title: "Build box")
        workspace.splitActivePane(direction: .horizontal)
        let panes = workspace.terminalTabs.panes.map(\.payload)
        XCTAssertEqual(panes.count, 2)
        XCTAssertEqual(panes.map(\.serverProfileID), [hostID, hostID])
        XCTAssertEqual(panes.map(\.tabTitle), ["Build box", "Build box"])
        XCTAssertTrue(panes.allSatisfy(\.isProviderTerminal))
        XCTAssertEqual(workspace.focusedTerminalServerID, hostID)
    }

    /// 目标已经不在目录里：停在失败页，说清楚为什么；不登记（命令行等不到一个连不上的会话）。
    func testAPaneOfAMissingTargetFailsWithTheReason() async throws {
        let directory = try await directory([])
        let registry = TerminalSessionRegistry()
        let pane = PaneModel(serverProfileID: ProviderHostID.make(base: "https://gone.example.com", targetID: "x"),
                             tabTitle: "Gone")
        pane.registrar = TerminalSessionRegistrar(registry: registry, windowID: UUID(),
                                                  windowKind: TerminalWindowKind.terminal)
        await pane.connect(provider: directory)
        XCTAssertEqual(pane.session.connectionState, .failed(ProviderCopy.stopped(.targetGone)))
        XCTAssertEqual(registry.entries, [])
    }

    /// 连上之后按主机编号登记（命令行的 `terminal open` 按它等会话），断了的重连进度与「需要用户处理」交给窗格顶上的提示，
    /// 点「重试」接着接回同一个终端；关掉窗格注销。
    func testAConnectedProviderPaneRegistersAndReportsReconnecting() async throws {
        let hostID = ProviderHostID.make(base: "https://provider.example.com", targetID: "box")
        let registry = TerminalSessionRegistry()
        let pane = PaneModel(serverProfileID: hostID, tabTitle: "Build box")
        pane.registrar = TerminalSessionRegistrar(registry: registry, windowID: UUID(),
                                                  windowKind: TerminalWindowKind.terminal)
        let backend = FakeReconnectingBackend()
        await pane.connect(name: "Build box", timing: "provider") { backend }
        XCTAssertEqual(pane.session.connectionState, .connected)
        XCTAssertEqual(registry.entries.map(\.serverID), [hostID])
        XCTAssertEqual(registry.entries.map(\.serverName), ["Build box"])

        backend.reconnectingContinuation.yield(true)
        backend.failureContinuation.yield("timed out")
        try await waitUntil { pane.reconnect.isReconnecting && pane.reconnect.failure == "timed out" }
        backend.attentionContinuation.yield("credential rejected")
        try await waitUntil { pane.reconnect.attention == "credential rejected" }
        pane.reconnect.retry()
        XCTAssertNil(pane.reconnect.attention)
        try await waitUntil { await backend.retries == 1 }

        pane.dispose()
        XCTAssertEqual(registry.entries, [])
        XCTAssertFalse(pane.reconnect.isReconnecting)
    }

    // MARK: - 文件

    /// 文件通道断了：浏览器经调用方给的入口重新开一个会话，留在原来的目录。
    func testFilesReconnectThroughTheGivenOpenerAndStayInTheDirectory() async throws {
        let first = MockSFTP(tree: ["/home/user": [], "/srv": []])
        let second = MockSFTP(tree: ["/home/user": [], "/srv": []])
        let sessions = SessionQueue([first, second])
        let browser = FileBrowserModel(sortOptions: RemoteEntrySortOptions(key: .name, ascending: true,
                                                                           foldersFirst: true, showHidden: true),
                                       resolvesOwnerNames: false, defaults: try defaults())
        await browser.connect(name: "provider") { try sessions.next() }
        XCTAssertEqual(browser.state, .browsing)
        XCTAssertEqual(browser.currentPath, "/home/user")
        await browser.load("/srv")
        XCTAssertEqual(browser.currentPath, "/srv")

        await first.setListError(ProviderChannelError.disconnected)
        await browser.refresh()
        XCTAssertEqual(browser.state, .browsing)
        XCTAssertEqual(browser.currentPath, "/srv")
        XCTAssertEqual(sessions.opened, 2)
        let listed = await second.listCalls
        XCTAssertEqual(listed, ["/srv"])
        browser.dispose()
    }

    /// 只读的目标：改动被拒时直说是只读，不说成一般的「权限不足」。
    func testWritesRefusedOnAReadOnlyTargetSaySo() async throws {
        let browser = FileBrowserModel(sortOptions: nil, resolvesOwnerNames: false, defaults: try defaults())
        await browser.connect(name: "provider", readOnly: true) { MockSFTP(tree: ["/home/user": []]) }
        browser.report(POSIXError(.EACCES), action: "重命名")
        XCTAssertEqual(browser.transientError, "重命名失败：这个目标是只读的。")

        let writable = FileBrowserModel(sortOptions: nil, resolvesOwnerNames: false, defaults: try defaults())
        await writable.connect(name: "provider") { MockSFTP(tree: ["/home/user": []]) }
        writable.report(POSIXError(.EACCES), action: "重命名")
        XCTAssertNotEqual(writable.transientError, "重命名失败：这个目标是只读的。")
        browser.dispose()
        writable.dispose()
    }

    // MARK: - 工具

    private func defaults() throws -> UserDefaults {
        let name = "uTerm.tests.provider-files-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("等不到条件成立")
    }

    /// Provider 查看器窗口复用 `RemoteDesktopContent` 且场景不注入 `RemoteMacDirectory`；
    /// 挂载与布局时绝不能因缺少 `RemoteMacDirectory` 环境对象崩溃。
    func testProviderViewerMountsRemoteDesktopContentWithoutRemoteMacDirectory() {
        let target = Self.target("desk", features: ["screen", "pointer"])
        let session = ProviderDesktopSource.session(target: target, maxWidth: 1280, maxHeight: 720,
                                                    maxFrameRate: 60) { _ in nil }
        let model = RemoteDesktopWindowModel(client: session.client, session: session)
        defer { model.close() }

        let size = NSSize(width: 640, height: 420)
        let host = NSHostingView(rootView: RemoteDesktopContent(model: model)
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ProbeWindow.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], contentView: host, placement: .offScreen)
        defer { window.orderOut(nil) }

        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
    }
}

/// 按顺序交出几个文件会话，数开过几次。
@MainActor
private final class SessionQueue {
    private var sessions: [MockSFTP]
    private(set) var opened = 0

    init(_ sessions: [MockSFTP]) { self.sessions = sessions }

    func next() throws -> MockSFTP {
        opened += 1
        guard !sessions.isEmpty else { throw ProviderChannelError.disconnected }
        return sessions.removeFirst()
    }
}

/// 自己重连的后端：测试经三个 continuation 报重连进度、原因与「要用户处理」。
private actor FakeReconnectingBackend: ReconnectingTerminalBackend {
    nonisolated let outputItems: AsyncStream<TerminalOutputItem>
    nonisolated let exitStream: AsyncStream<Void>
    nonisolated let reconnecting: AsyncStream<Bool>
    nonisolated let attention: AsyncStream<String?>
    nonisolated let reconnectFailure: AsyncStream<String?>
    nonisolated let reconnectingContinuation: AsyncStream<Bool>.Continuation
    nonisolated let attentionContinuation: AsyncStream<String?>.Continuation
    nonisolated let failureContinuation: AsyncStream<String?>.Continuation
    private let outputContinuation: AsyncStream<TerminalOutputItem>.Continuation
    private(set) var retries = 0

    init() {
        (outputItems, outputContinuation) = AsyncStream.makeStream(of: TerminalOutputItem.self)
        (exitStream, _) = AsyncStream.makeStream(of: Void.self)
        (reconnecting, reconnectingContinuation) = AsyncStream.makeStream(of: Bool.self)
        (attention, attentionContinuation) = AsyncStream.makeStream(of: String?.self)
        (reconnectFailure, failureContinuation) = AsyncStream.makeStream(of: String?.self)
    }

    func connect() async throws {}
    func write(_ data: Data) async {}
    func resize(cols: UInt16, rows: UInt16) async {}
    func close() async { outputContinuation.finish() }
    func retryAfterAttention() async { retries += 1 }
}
