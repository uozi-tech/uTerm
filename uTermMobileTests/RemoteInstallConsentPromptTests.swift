import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import uTermMobile

/// 往主机上装东西前的确认框（根视图上的 `.alert`）：几台主机同时在等回答时，一问结束（关了那个标签、或者答了）
/// 下一问要接着弹出来。之前 `isPresented` 一直是 true、只换了内容，SwiftUI 不再弹，后面的会话一直停在「正在连接」。
///
/// 用 `RemoteInstallConsentCenter.shared`（根视图读的就是它）和一次性的主机键；不在用例里替用户回答，
/// 结束时撤掉还在等的，并忘掉用例里记下的选择（测试宿主和正式版共用一份偏好）。
@MainActor
final class RemoteInstallConsentPromptTests: XCTestCase {
    private let center = RemoteInstallConsentCenter.shared

    func testNextQuestionShowsAfterTheFirstIsWithdrawn() async throws {
        defer { MobileProbeWindow.closeAll() }
        let window = try await mountRoot()
        let first = host("first"), second = host("second")
        let firstAsk = Task { await center.decide(.sessionHolder, on: first) }
        let secondAsk = Task { await center.decide(.sessionHolder, on: second) }
        defer { firstAsk.cancel(); secondAsk.cancel() }

        try await waitForAlert(titled: RemoteInstallRequest(item: .sessionHolder, host: first).title, in: window)
        firstAsk.cancel()   // 等第一问的那个标签关掉了
        let firstAnswer = await firstAsk.value
        XCTAssertNil(firstAnswer, "关掉的那一问算没问到")

        try await waitForAlert(titled: RemoteInstallRequest(item: .sessionHolder, host: second).title, in: window)
    }

    func testNextQuestionShowsAfterTheFirstIsAnswered() async throws {
        defer { MobileProbeWindow.closeAll() }
        let window = try await mountRoot()
        let first = host("answered"), second = host("waiting")
        defer { center.store.forget(first); center.store.forget(second) }
        let firstAsk = Task { await center.decide(.sessionHolder, on: first) }
        let secondAsk = Task { await center.decide(.sessionHolder, on: second) }
        defer { firstAsk.cancel(); secondAsk.cancel() }

        let alert = try await waitForAlert(titled: RemoteInstallRequest(item: .sessionHolder, host: first).title,
                                           in: window)
        try tap(alert, button: RemoteInstallRequest(item: .sessionHolder, host: first).declineTitle)
        let firstAnswer = await firstAsk.value
        XCTAssertEqual(firstAnswer, false)

        try await waitForAlert(titled: RemoteInstallRequest(item: .sessionHolder, host: second).title, in: window)
    }

    // MARK: - 夹具

    private struct AlertMissing: Error {}

    private func host(_ label: String) -> RemoteInstallHost {
        RemoteInstallHost(key: "addr:consent-probe-\(label)-\(UUID().uuidString)", name: "probe-\(label)")
    }

    private func mountRoot() async throws -> UIWindow {
        let container = try MobileFixtures.modelContainer(seed: .smoke)
        let lan = LANSyncCoordinator(role: .receiver, preferences: SharedPreferencesSync(),
                                     dataStore: LANSyncDataStore(container: container))
        let root = MobileRootView()
            .environment(MobileStore())
            .environment(CloudKitSyncMonitor())
            .environment(lan)
            .environment(RemoteMacDirectory(identity: RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())))
            .modelContainer(container)
        let (window, _) = MobileProbeWindow.make(placement: .visibleOnScreen, rootView: root)
        for _ in 0..<40 where !center.isPresented {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(center.isPresented, "根视图挂上之后才有地方弹框")
        try await Task.sleep(for: .seconds(1))
        return window
    }

    /// 等窗口上弹出这个标题的系统弹框（最多 3 秒）。
    @discardableResult
    private func waitForAlert(titled title: String, in window: UIWindow,
                              file: StaticString = #filePath, line: UInt = #line) async throws -> UIAlertController {
        for _ in 0..<60 {
            if let alert = presentedAlert(in: window), alert.title == title, !alert.isBeingDismissed {
                return alert
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = presentedAlert(in: window)?.title ?? "没有弹框"
        XCTFail("没弹出「\(title)」，现在是：\(shown)", file: file, line: line)
        throw AlertMissing()
    }

    private func presentedAlert(in window: UIWindow) -> UIAlertController? {
        var controller = window.rootViewController
        while let next = controller?.presentedViewController {
            if let alert = next as? UIAlertController { return alert }
            controller = next
        }
        return nil
    }

    /// 点弹框上的按钮：走 `UIAlertAction` 自己的处理（SwiftUI 的按钮动作挂在那里）。
    private func tap(_ alert: UIAlertController, button title: String) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title }, "弹框上没有「\(title)」")
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = try XCTUnwrap(action.value(forKey: "handler") as AnyObject?)
        let block = unsafeBitCast(handler, to: Handler.self)
        alert.dismiss(animated: false) { block(action) }
    }
}
