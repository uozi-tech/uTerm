import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 启动时恢复上次的终端标签：要等订阅状态读出来，刚装完 App 时要好几秒。这期间用户已经在主机页上点开了东西，
/// 工作区就不该再滑进来垫在底下（2026-12-09 Duo：Mac 面板和「在哪个目录打开？」底下滑进来一个连接中的终端）。
@MainActor
final class LaunchTabRestoreTests: XCTestCase {
    private var archive: MobileTerminalTabArchive {
        var archive = MobileTerminalTabArchive()
        archive.tabs = [.init(hostID: UUID(), sessionID: UUID())]
        archive.showsWorkspace = true
        return archive
    }

    func testRevealsWorkspaceWhenNobodyTouchedYet() {
        XCTAssertTrue(MobileTerminalTabRestorer.revealsWorkspace(archive: archive, hasTabs: true, touchedBeforeRestore: false))
    }

    /// 用户报的那次：恢复之前已经碰过屏幕，标签照样开回来，但工作区不滑出来。
    func testKeepsWorkspaceHiddenOnceTheUserTouchedTheScreen() {
        XCTAssertFalse(MobileTerminalTabRestorer.revealsWorkspace(archive: archive, hasTabs: true, touchedBeforeRestore: true))
    }

    func testRespectsArchiveAndOpenedTabs() {
        var hidden = archive
        hidden.showsWorkspace = false
        XCTAssertFalse(MobileTerminalTabRestorer.revealsWorkspace(archive: hidden, hasTabs: true, touchedBeforeRestore: false))
        XCTAssertFalse(MobileTerminalTabRestorer.revealsWorkspace(archive: archive, hasTabs: false, touchedBeforeRestore: false))
    }

    /// 第一下触摸报一次、之后不再报；只看不拦，底下的按钮照样收到点击。
    func testFirstTouchObserverReportsOnceWithoutSwallowingTaps() async throws {
        defer { MobileProbeWindow.closeAll() }
        let state = TouchState()
        // 点击目标用 UIKit 的点按手势：合成触摸点不到 SwiftUI 的 Button（不挂观察者也一样，2026-12-09 Duo 上试过）。
        let root = TapTarget { state.buttonTaps += 1 }
            .background { FirstTouchObserver { state.observed += 1 } }
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 300, height: 300),
                                                 placement: .visibleOnScreen, rootView: root)
        try await Task.sleep(for: .milliseconds(500))
        let recognizersBefore = window.gestureRecognizers?.count ?? 0
        let finger = try SyntheticFinger(window: window)
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        for _ in 0..<2 {
            try finger.down(at: center)
            try await Task.sleep(for: .milliseconds(60))
            try finger.up()
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTAssertEqual(state.observed, 1, "第一下报一次，之后不再报")
        XCTAssertEqual(state.buttonTaps, 2, "观察者不能吞掉点击")
        XCTAssertEqual(window.gestureRecognizers?.count ?? 0, recognizersBefore - 1, "报过之后识别器要从窗口上摘掉")
    }
}

extension LaunchTabRestoreTests {
    /// 对照：不挂观察者时合成点击点得到点击目标（上一条的「没吞掉」才有意义）。
    func testControlSyntheticTapReachesButton() async throws {
        defer { MobileProbeWindow.closeAll() }
        let state = TouchState()
        let root = TapTarget { state.buttonTaps += 1 }
        let (window, _) = MobileProbeWindow.make(size: CGSize(width: 300, height: 300),
                                                 placement: .visibleOnScreen, rootView: root)
        try await Task.sleep(for: .milliseconds(500))
        let finger = try SyntheticFinger(window: window)
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        try finger.down(at: center)
        try await Task.sleep(for: .milliseconds(60))
        try finger.up()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(state.buttonTaps, 1)
    }
}

@MainActor
private final class TouchState {
    var observed = 0
    var buttonTaps = 0
}

/// 整块都能点的 UIKit 视图，点一下调一次 `onTap`。
private struct TapTarget: UIViewRepresentable {
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .systemBlue
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap)))
        return view
    }

    func updateUIView(_: UIView, context: Context) {}

    final class Coordinator: NSObject {
        let onTap: () -> Void
        init(onTap: @escaping () -> Void) { self.onTap = onTap }
        @objc func tap() { onTap() }
    }
}
