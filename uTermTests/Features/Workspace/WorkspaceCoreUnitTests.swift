import SwiftUI
import XCTest
@testable import uTerm

final class ExternalFileStagerTests: XCTestCase {
    func testStagesSameNameIntoDistinctPrivateLocations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("uTermStagerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = try ExternalFileStager.stage(
            data: Data("one".utf8), suggestedName: "report.txt", rootDirectory: root)
        let second = try ExternalFileStager.stage(
            data: Data("two".utf8), suggestedName: "report.txt", rootDirectory: root)

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "report.txt")
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two".utf8))
        XCTAssertEqual(try permissions(at: first), 0o600)
        XCTAssertEqual(try permissions(at: first.deletingLastPathComponent()), 0o700)
    }

    func testSanitizesPathAndControlCharacters() {
        XCTAssertEqual(ExternalFileStager.sanitizedFileName("../../secret\n.txt"),
                       "secret_.txt")
        XCTAssertEqual(ExternalFileStager.sanitizedFileName(".."), "download")
        XCTAssertEqual(ExternalFileStager.sanitizedFileName(""), "download")
    }

    private func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }
}

@MainActor
final class PaneModelTests: XCTestCase {
    func testHoldsTerminalSession() {
        let server = UUID()
        let pane = PaneModel(serverProfileID: server)
        XCTAssertEqual(pane.serverProfileID, server)
        // session 是终端独占的不可变属性，单元测试只验证它存在。
        XCTAssertNotNil(pane.session)
    }

    func testCanHoldFileBuffer() {
        let buffer = FileBuffer(remotePath: "/tmp/readme.md", kind: .markdown)
        let pane = PaneModel(serverProfileID: UUID(), fileBuffer: buffer)
        XCTAssertEqual(pane.fileBuffer?.id, buffer.id)
    }
}

/// 注册表里的 title 必须是稳定的名字；shell 设的标题要经 `displayTitle(of:)` 现读，不进 `entries`。
@MainActor
final class RegistryTitleIsolationTests: XCTestCase {

    func testShellTitleDoesNotReachRegistryThroughSync() async {
        let registry = TerminalSessionRegistry()
        let workspace = WorkspaceModel()
        workspace.attachSessionRegistry(registry, windowID: UUID(), windowKind: TerminalWindowKind.workspace)
        let tabID = workspace.openServer(profileID: UUID(), title: "生产 web")
        let pane = workspace.terminalTabs.panes.first { $0.id == tabID }!.payload
        workspace.sessionRegistrar?.register(paneID: pane.id, serverID: pane.serverProfileID,
                                             serverName: "prod-1", session: pane.session)

        pane.session.feedOutput(text: "\u{1b}]0;vim secrets.env\u{07}")
        XCTAssertEqual(pane.session.shellTitle, "vim secrets.env")
        workspace.syncTerminalTitles()
        workspace.syncFocusedTerminalSession()

        XCTAssertEqual(registry.snapshots().first?.title, "生产 web")
        XCTAssertEqual(registry.snapshots().first?.serverName, "prod-1")
    }
}

@MainActor
final class StatusBarViewTests: XCTestCase {
    func testCPULoadSummaryIncludesLoadCoresAndCPU() {
        XCTAssertEqual(
            StatusBarView.cpuLoadSummary(load: "0.42", cpuPercent: 64, cores: 8),
            "负载 0.42 · 8 核 · CPU 64%"
        )
    }

    func testCPULoadSummaryFallsBackWhenCoresAreMissing() {
        XCTAssertEqual(
            StatusBarView.cpuLoadSummary(load: "0.42", cpuPercent: 64, cores: nil),
            "负载 0.42 · CPU 64%"
        )
    }

    @MainActor
    func testTransferStatusIconUsesFixedCenteredFrame() {
        let chipHeight = SFTPTransfersDockLayout.statusChipHeight
        let iconFrame = SFTPTransfersDockLayout.statusIconFrame

        XCTAssertEqual(chipHeight, 22)
        XCTAssertEqual(iconFrame.height, chipHeight)
        XCTAssertEqual(iconFrame.width, 12)
    }

    @MainActor
    func testTransferStatusIconNudgesArrowToVisualCenter() {
        let arrowYOffset = SFTPTransfersDockLayout.statusArrowYOffset

        XCTAssertGreaterThan(arrowYOffset, 0)
        XCTAssertLessThanOrEqual(arrowYOffset, 1)
    }
}

/// 工作区窗口的 ⌘K：主机那一组点了就在当前工作区开 shell，所以「仅 SFTP」的主机不能列进来
/// （同 `TerminalArea.hostChoices`、`TerminalWindowView.hostCommandItems`）。
@MainActor
final class WorkspaceCommandPaletteFactoryTests: XCTestCase {
    func test_sftp_only_hosts_are_not_offered_as_shells() {
        let shell = ServerProfile()
        shell.name = "web-1"
        let sftpOnly = ServerProfile()
        sftpOnly.name = "backup-box"
        sftpOnly.sftpOnly = true

        let actions = WorkspaceCommandPaletteFactory.Actions(openWelcome: {}, openGroups: {}, openImport: {},
                                                             openSettings: {})
        let items = WorkspaceCommandPaletteFactory.items(profiles: [shell, sftpOnly], workspace: WorkspaceModel(),
                                                         actions: actions)
        let hosts = items.filter { $0.kind == .host }.map(\.title)
        XCTAssertEqual(hosts, ["web-1"])
    }
}

final class WorkspaceWindowIDTests: XCTestCase {
    func testCodableRoundTrip() throws {
        let original = WorkspaceWindowID(id: UUID(), serverID: UUID())
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(WorkspaceWindowID.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testSameServerWindowIDsAreEqual() {
        let serverID = UUID()
        let a = WorkspaceWindowID(serverID: serverID)
        let b = WorkspaceWindowID(serverID: serverID)
        XCTAssertEqual(a, b)
    }
}
