import Network
import SwiftUI
import XCTest
@testable import uTermMobile

/// 与 Mac 上的联调服务（`RemoteSimulatorHarnessTests`，带 `UTERM_HARNESS_DESKTOP=1`）走一遍原生触摸：打开真的远程桌面页，
/// 什么都不点，等它自己取出密码、登录好，再按住画面，手指要原样到 Mac，不能再变成鼠标。
///
/// 默认跳过：`TEST_RUNNER_UTERM_HARNESS_PORT=<端口>`（服务在别的 Mac 上时另给 `TEST_RUNNER_UTERM_HARNESS_HOST`）。只在模拟器上跑。
@MainActor
final class RemoteNativeTouchRealMacTests: XCTestCase {
    func testTouchModeTurnsOnNativeTouchByItself() async throws {
        try await run(curtained: false)
    }

    /// 帘幕盖着屏时用不了，关掉之后自己接上。
    func testNativeTouchTurnsOnByItselfAfterTheCurtainIsOff() async throws {
        try await run(curtained: true)
    }

    private func run(curtained: Bool) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["UTERM_HARNESS_PORT"].flatMap({ NWEndpoint.Port($0) }) else { throw XCTSkip("没有设置 UTERM_HARNESS_PORT，跳过") }
        let defaults = UserDefaults.standard
        let keys = [DefaultsKey.remoteDesktopTouchMode, DefaultsKey.remoteDesktopAssistPosition, DefaultsKey.remoteDesktopNativeTouchDeclined]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }
        defaults.set(true, forKey: keys[0])
        defaults.removeObject(forKey: keys[1])
        defaults.removeObject(forKey: keys[2])

        let client = RemoteMacClient(macName: "联调 Mac",
                                     endpoint: .hostPort(host: NWEndpoint.Host(environment["UTERM_HARNESS_HOST"] ?? "127.0.0.1"), port: port),
                                     identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage()))
        await client.connect()
        XCTAssertEqual(client.state, .connected)
        XCTAssertTrue(client.supportsNativeTouch)
        let macID = try XCTUnwrap(client.macDeviceID)
        let session = RemoteDesktopSession(client: client, maxWidth: 1206, maxHeight: 2622)
        await session.start()
        XCTAssertEqual(session.state, .streaming)
        if curtained {
            session.setCurtain(true)
            try await waitUntil("挂上帘幕") { session.screen.curtained }
        }
        let vault = MemoryRemoteUnlockStore()
        try vault.save("test-login", forMac: macID)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try XCTUnwrap(scene.windows.first { $0.isKeyWindow } ?? scene.windows.first)
        let original = window.rootViewController
        defer {
            window.rootViewController = original
            session.stop()
            client.disconnect()
        }
        window.rootViewController = UIHostingController(rootView: RemoteDesktopScreen(client: client, started: session, toolbar: true,
                                                                                      gestureIntro: false, vault: vault, onClose: {}))
        window.makeKeyAndVisible()
        // `TEST_RUNNER_UTERM_HARNESS_HOLD=<秒>`：停住，从外面看样子、用模拟器的触摸点。
        if let hold = environment["UTERM_HARNESS_HOLD"].flatMap(Double.init) {
            print("原生触摸联调：可以操作了")
            try await Task.sleep(for: .seconds(hold))
            return
        }
        if session.screen.curtainBlocksTouch {
            try await Task.sleep(for: .seconds(2))
            XCTAssertFalse(session.usesNativeTouch)
            session.setCurtain(false)
        }
        try await waitUntil("取出密码、登录成功") { session.usesNativeTouch }
        print("原生触摸联调：已打开")
        // 不等，隔不到 2 秒连着试三次：真机上就是这样一直没换过来的（见 `RemoteNativeTouchCanvasTests`）。
        let finger = try SyntheticFinger(window: window)
        let start = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        for _ in 0..<3 {
            try finger.down(at: start)
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(16))
                try finger.hold()
            }
            for step in 1...20 {
                try finger.move(to: CGPoint(x: start.x, y: start.y - CGFloat(step) * 4))
                try await Task.sleep(for: .milliseconds(16))
            }
            try finger.up()
            try await Task.sleep(for: .milliseconds(800))
        }
        try await Task.sleep(for: .seconds(1))
        print("原生触摸联调：送完了")
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { throw XCTestError(.timeoutWhileWaiting, userInfo: [NSLocalizedDescriptionKey: what]) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
