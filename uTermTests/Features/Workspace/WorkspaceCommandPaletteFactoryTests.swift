import XCTest
@testable import uTerm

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
