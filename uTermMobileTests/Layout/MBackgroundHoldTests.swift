import UIKit
import XCTest
@testable import uTermMobile

/// `MBackgroundHold`：所在的 scene 进后台起算，回前台或到点结束；别的 scene 的通知不理。
/// 接到外壳上的效果见 `CoveredLayersFreezeTests`。
@MainActor
final class MBackgroundHoldTests: XCTestCase {
    private func make(window: Duration = .seconds(30)) throws -> (MBackgroundHold, NotificationCenter, UIScene, () -> [Bool]) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first)
        let center = NotificationCenter()
        let hold = MBackgroundHold(center: center, window: window) { scene }
        var changes: [Bool] = []
        hold.onChange = { changes.append($0) }
        return (hold, center, scene, { changes })
    }

    func testFollowsItsScene() throws {
        let (hold, center, scene, changes) = try make()
        XCTAssertFalse(hold.active)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertTrue(hold.active, "进后台的那一下当场开始")
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        XCTAssertFalse(hold.active, "回前台结束")
        XCTAssertEqual(changes(), [true, false], "同一段只报一次开始、一次结束")
    }

    func testIgnoresOtherScenes() throws {
        let (hold, center, scene, changes) = try make()
        center.post(name: UIScene.didEnterBackgroundNotification, object: NSObject())
        XCTAssertFalse(hold.active)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        center.post(name: UIScene.willEnterForegroundNotification, object: NSObject())
        XCTAssertTrue(hold.active, "别的 scene 回前台不算")
        XCTAssertEqual(changes(), [true])
    }

    func testEndsOnItsOwnAfterTheWindow() async throws {
        let (hold, center, scene, changes) = try make(window: .milliseconds(150))
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        XCTAssertTrue(hold.active)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(hold.active, "到点自己结束，之后照常跟着系统走")
        XCTAssertEqual(changes(), [true, false])
        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        XCTAssertEqual(changes(), [true, false], "已经结束了，回前台不再报")
    }

    func testNoSceneNoHold() {
        let center = NotificationCenter()
        let hold = MBackgroundHold(center: center) { nil }
        center.post(name: UIScene.didEnterBackgroundNotification, object: NSObject())
        XCTAssertFalse(hold.active, "还没上窗口：没有可定住的东西")
    }
}
