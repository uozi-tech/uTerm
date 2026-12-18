import XCTest
@testable import uTerm

/// 独立窗口：那台 Mac 锁屏时要说出来、能解锁（2026-12-18 user：点了没反应，其实是 Mac 锁着，点击全落在登录界面上）。
@MainActor
final class RemoteWindowProxyLockTests: XCTestCase {
    func test_locked_mac_shows_an_unlock_form_and_holds_input() throws {
        let notice = try XCTUnwrap(RemoteWindowProxyHub.lockNotice(for: .unlock, macName: "Studio", unlocking: false, error: nil))
        XCTAssertTrue(notice.title.contains("Studio"))
        XCTAssertNotNil(notice.form)
        XCTAssertFalse(notice.working)
        XCTAssertFalse(RemoteWindowProxyHub.forwardsInput(lock: notice), "锁着时键鼠不能落到登录界面上")

        let failed = try XCTUnwrap(RemoteWindowProxyHub.lockNotice(for: .unlock, macName: "Studio", unlocking: false, error: "密码不对"))
        XCTAssertEqual(failed.message, "密码不对")
        XCTAssertEqual(RemoteWindowProxyHub.lockNotice(for: .unlock, macName: "Studio", unlocking: true, error: nil)?.working, true)
    }

    func test_without_remote_unlock_only_a_caption_is_shown() throws {
        let notice = try XCTUnwrap(RemoteWindowProxyHub.lockNotice(for: .caption("说明"), macName: "Studio", unlocking: false, error: nil))
        XCTAssertNil(notice.form)
        XCTAssertEqual(notice.message, "说明")
        XCTAssertTrue(RemoteWindowProxyHub.forwardsInput(lock: notice), "没开远程解锁时仍可直接在锁屏上输密码")
        XCTAssertNil(RemoteWindowProxyHub.lockNotice(for: .none, macName: "Studio", unlocking: false, error: nil))
        XCTAssertTrue(RemoteWindowProxyHub.forwardsInput(lock: nil))
    }

    func test_metadata_from_before_the_lock_notice_still_decodes() throws {
        let old = #"{"appName":"A","macName":"M","windowTitle":"T","displayWidth":1,"displayHeight":1,"isRDMA":false,"canControl":true}"#
        XCTAssertNil(try JSONDecoder().decode(WindowProxyWire.Metadata.self, from: Data(old.utf8)).lock)
    }
}
