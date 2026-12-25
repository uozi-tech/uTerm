import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 真键盘升、降一次，终端改几次大小、远端收到几次 SIGWINCH（竖屏、横屏各几轮）。
///
/// 每次都让 Claude Code / vim 整屏重画一遍，所以只该有一次。容器在动画途中会经过一串中间尺寸，
/// 由 `TerminalResizeSettler` 停稳 80 ms 才提交；两段布局隔得比这还久就会漏成两次，只有真键盘看得出来。
@MainActor
final class KeyboardResizeCountTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    func testPortraitKeyboardResizesTheTerminalOnce() async throws {
        try await check(.portrait)
    }

    func testLandscapeKeyboardResizesTheTerminalOnce() async throws {
        try await check(.landscapeRight)
    }

    private func check(_ orientation: UIInterfaceOrientationMask) async throws {
        for _ in 0..<150 where UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(100))
        }
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "App 不在前台，不弹键盘")
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let profile = try XCTUnwrap(MobileFixtures.firstServer(in: container))
        let relay = HostKeyChallengeRelay()
        let store = MobileStore()
        store.showWorkspace = true
        let (work, handles) = MobileFakeTerminal.sessions(
            count: 1, hosts: [profile],
            script: MobileFakeTerminalScript(linesPerSecond: 200, seconds: 1, corpus: .ansiColor),
            container: container, relay: relay)
        let controller = try XCTUnwrap(work.terminalTabs.first).controller
        defer { controller.close() }
        // 不用 MobileProbeWindow：它关了安全区，键盘顶不动布局。
        let win = UIWindow(windowScene: try XCTUnwrap(MobileProbeWindow.activeScene()))
        win.windowLevel = .alert + 1
        win.rootViewController = UIHostingController(rootView: WorkspaceScreen()
            .environment(store).environment(relay).environment(work)
            .environment(\.mAccent, M.accentInk).modelContainer(container))
        win.makeKeyAndVisible()
        window = win
        win.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
        _ = await MobileFakeTerminal.waitUntilConnected(controller)
        try await Task.sleep(for: .seconds(3))
        // 展开的 Duo 不一定听 `requestGeometryUpdate`：没转成就跳过，免得把横屏的读数当成竖屏的。
        print("KBRESIZE window=\(win.bounds.size) iOS=\(UIDevice.current.systemVersion)")
        guard (win.bounds.height > win.bounds.width) == (orientation == .portrait) else {
            throw XCTSkip("系统没转到要测的方向，窗口 \(win.bounds.size)")
        }

        let terminal = controller.terminal
        let transport = try XCTUnwrap(handles.first?.latest)
        controller.ownsKeyboard = true
        controller.collapseKeyboard()
        try await Task.sleep(for: .seconds(1.5))

        var failures: [String] = []
        for round in 1...4 {
            for up in [true, false] {
                let tag = "\(orientation == .portrait ? "portrait" : "landscape") #\(round) \(up ? "up" : "down")"
                let reports = terminal.resizeReports
                let sent = await transport.resizeCount
                let before = terminal.grid?.rows ?? 0
                let start = CACurrentMediaTime()
                var last = "", heights: Set<CGFloat> = []
                if up { controller.showKeyboard() } else { controller.collapseKeyboard() }
                while CACurrentMediaTime() - start < 2 {
                    let box = terminal.view.superview?.bounds.height ?? 0
                    heights.insert(box)
                    let line = "container=\(box) terminal=\(terminal.view.frame.height) rows=\(terminal.grid?.rows ?? 0) reports=\(terminal.resizeReports - reports)"
                    if line != last {
                        last = line
                        print("KBRESIZE \(tag) +\(Int((CACurrentMediaTime() - start) * 1000))ms \(line)")
                    }
                    try await Task.sleep(for: .milliseconds(4))
                }
                let after = terminal.grid?.rows ?? 0
                let engine = terminal.resizeReports - reports
                let remote = await transport.resizeCount - sent
                print("KBRESIZE RESULT \(tag): rows \(before)->\(after) container-heights=\(heights.count) engine=\(engine) remote=\(remote)")
                if before == after { throw XCTSkip("键盘没顶动终端（接着外接键盘？）") }
                if engine != 1 || remote != 1 { failures.append("\(tag): engine=\(engine) remote=\(remote)") }
            }
        }
        XCTAssertEqual(failures, [], "键盘升降一次，终端只该改一次大小")
    }
}
