import AppKit
import SwiftUI
import UDesignKit
import XCTest
@testable import uTerm

final class WorkspaceChromeTitleTests: XCTestCase {
    func testWindowMoveDoesNotAdjustFrameForScreenLayout() {
        WindowMoveBehavior.disableScreenLayoutAdjustment()

        let value = UserDefaults.standard.object(forKey: "NSScreenLayoutAdjustOnWindowMove") as? Bool
        XCTAssertEqual(value, false)
    }

    func testServerChromeTitleAppendsGroupName() {
        XCTAssertEqual(
            ServerChromeTitle.serverTitle(serverName: "demo-server", groupName: "prod"),
            "demo-server · prod"
        )
    }

    func testServerChromeTitleOmitsBlankGroupName() {
        XCTAssertEqual(
            ServerChromeTitle.serverTitle(serverName: "demo-server", groupName: nil),
            "demo-server"
        )
        XCTAssertEqual(
            ServerChromeTitle.serverTitle(serverName: "demo-server", groupName: "   "),
            "demo-server"
        )
    }

    func testSFTPChromeTitleIncludesServerAndGroupName() {
        XCTAssertEqual(
            ServerChromeTitle.sftpWindowTitle(serverName: "demo-server", groupName: "prod"),
            "demo-server · prod — SFTP"
        )
    }

    func testWindowTitlesPutContentBeforeWindowKind() {
        XCTAssertEqual(
            ServerChromeTitle.terminalWindowTitle(serverName: "demo-server", groupName: "prod"),
            "demo-server · prod — 终端"
        )
        XCTAssertEqual(
            ServerChromeTitle.portForwardWindowTitle(serverName: "demo-server", groupName: nil),
            "demo-server — 端口转发"
        )
        XCTAssertEqual(
            ServerChromeTitle.parallelRunWindowTitle(commandName: "重启 nginx"),
            "重启 nginx — 并行执行"
        )
        XCTAssertEqual(
            ServerChromeTitle.localShellWindowTitle(tabTitle: "zsh 2"),
            "zsh 2 — 本机终端"
        )
    }

    func testWindowTitlesFallBackToWindowKindWithoutContent() {
        XCTAssertEqual(ServerChromeTitle.parallelRunWindowTitle(commandName: nil), "并行执行")
        XCTAssertEqual(ServerChromeTitle.localShellWindowTitle(tabTitle: nil), "本机终端")
    }

    @MainActor
    func testLocalShellWindowTitleFollowsActiveTab() throws {
        let windowModel = TerminalWindowModel(local: LocalShellWindowModel(startShell: { _ in }))
        let model = windowModel.local
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let title = WindowTitleView(), content = NSView()
        content.addSubview(title)
        window.contentView = content
        let following = UDObservation { title.title = TerminalWindowPage.windowTitle(windowModel, serverName: nil, groupName: nil) }
        defer { withExtendedLifetime(following) {} }

        waitForTitle("终端", in: window)

        let firstID = model.addTab()
        let firstPane = try XCTUnwrap(model.active)
        let shellName = firstPane.defaultTitle
        waitForTitle("\(shellName) — 本机终端", in: window)

        firstPane.session.receiveShellTitle("~/Workspace/uTerm")
        waitForTitle("~/Workspace/uTerm — 本机终端", in: window)

        model.addTab()
        waitForTitle("\(shellName) 2 — 本机终端", in: window)

        XCTAssertTrue(model.close(try XCTUnwrap(model.active?.id)))
        XCTAssertEqual(model.active?.id, firstID)
        waitForTitle("~/Workspace/uTerm — 本机终端", in: window)
        model.disposeAll()
    }

    @MainActor
    private func waitForTitle(
        _ expected: String,
        in window: NSWindow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(2)
        while window.title != expected, Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(window.title, expected, file: file, line: line)
    }

    /// 标题栏里的 Agent 按钮跟着右栏的显隐换图标、提示和选中态。
    @MainActor
    func testAgentTitleBarButtonReflectsInspectorVisibility() async throws {
        let workspace = WorkspaceModel()
        defer { workspace.dispose() }
        let bar = WorkspaceTitleBar(workspace: workspace, title: { "生产 · A" }, forwardCount: { 2 }, onOpenForwarding: {})
        func buttons(in view: NSView) -> [WindowIconButton] { ((view as? WindowIconButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons) }
        let all = buttons(in: bar)
        XCTAssertTrue(all.contains { $0.badgeCount == 2 }, "端口转发按钮上没有个数")
        for isShown in [true, false] {
            workspace.uiState.rightInspectorPresented = isShown
            try await Task.sleep(for: .milliseconds(50))
            let agent = try XCTUnwrap(all.first { $0.button.systemImage.hasPrefix("bubble") })
            XCTAssertEqual(agent.button.systemImage, isShown ? "bubble.left.fill" : "bubble.left")
            XCTAssertEqual(agent.isSelected, isShown)
            XCTAssertEqual(agent.help, isShown ? String(localized: "隐藏 Agent（⌥⌘2）") : String(localized: "显示 Agent（⌥⌘2）"))
        }
    }
}
