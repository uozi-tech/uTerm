import SwiftUI
import XCTest
@testable import uTerm

/// 用户报：远程访问 Mac 上的终端时，被控机上弹出 Touch ID。替远端开的终端窗口锁着也要挂内容（shell 起得来）、
/// 不自动弹验证、内容盖着锁屏、键盘落不到终端上。
@MainActor
final class AppLockGateTests: XCTestCase {
    private final class Probe {
        var appeared = false
    }

    private func host(_ gate: some View) -> NSWindow {
        let view = NSHostingView(rootView: gate.frame(width: 320, height: 240))
        let window = ProbeWindow.make(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), contentView: view)
        addTeardownBlock { window.orderOut(nil) }
        return window
    }

    private func spin(until condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testRemoteWindowMountsContentWhileLockedWithoutPrompting() {
        let fake = FakeBiometricAuthenticator()
        fake.outcomes = [.success]
        let lock = AppLockModel(authenticator: fake, requireAuthAtLaunch: true)
        let access = AppLockRemoteAccess()
        access.begin(lock)
        let windowID = UUID()
        access.admit(windowID)

        let probe = Probe()
        let window = host(Color.clear.onAppear { probe.appeared = true }
            .appLockGate(lock, mountsContentWhileLocked: access.mountsWhileLocked(windowID)))
        spin { probe.appeared && window.firstResponder is AppLockKeyShield }

        XCTAssertTrue(probe.appeared, "锁着也挂内容：shell 才起得来")
        XCTAssertEqual(fake.callCount, 0, "不在被控机上弹 Touch ID")
        XCTAssertFalse(lock.isUnlocked)
        XCTAssertTrue(window.firstResponder is AppLockKeyShield, "键盘由锁屏挡住，落不到底下的终端")
    }

    func testOrdinaryWindowStillGatesAndPrompts() {
        let fake = FakeBiometricAuthenticator()
        fake.outcomes = [.canceled]
        let lock = AppLockModel(authenticator: fake, requireAuthAtLaunch: true)

        let probe = Probe()
        _ = host(Color.clear.onAppear { probe.appeared = true }.appLockGate(lock))
        spin { fake.callCount > 0 }

        XCTAssertFalse(probe.appeared, "本人打开的窗口照旧：没解锁不挂内容")
        XCTAssertEqual(fake.callCount, 1, "本人打开 uTerm 照旧自动验证")
    }

    func testRestoredWindowsAdmittedOnlyAfterRemoteAsked() {
        let lock = AppLockModel(authenticator: FakeBiometricAuthenticator(), requireAuthAtLaunch: true)
        let access = AppLockRemoteAccess()
        let before = UUID()
        access.admitIfActive(before)
        XCTAssertFalse(access.mountsWhileLocked(before), "本人打开 uTerm 时接回的窗口照旧要先解锁")

        access.begin(lock)
        let after = UUID()
        access.admitIfActive(after)
        XCTAssertTrue(access.mountsWhileLocked(after), "远端要过终端之后接回的窗口锁着也挂内容")
        XCTAssertFalse(access.mountsWhileLocked(nil))
    }
}
