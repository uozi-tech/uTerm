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

    func test_unlock_form_explains_why_it_did_not_unlock_by_itself() throws {
        let notice = try XCTUnwrap(RemoteWindowProxyHub.lockNotice(for: .unlock, macName: "Studio", unlocking: false, error: "密码不对",
                                                                   hint: "没装插件"))
        XCTAssertEqual(notice.message, "密码不对\n没装插件")
        let caption = try XCTUnwrap(RemoteWindowProxyHub.lockNotice(for: .caption("说明"), macName: "Studio", unlocking: false,
                                                                    error: nil, hint: nil))
        XCTAssertEqual(caption.message, "说明")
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

    func test_auth_prompt_banner_shows_undimmed_bottom_form_with_cancel_and_holds_input() throws {
        let prompt = RemoteDesktopAuthPrompt(id: 42, kind: .localAuthentication)
        let banner = RemoteDesktopAuthPromptBanner.actionable(
            prompt: prompt,
            title: "Studio 需要验证身份",
            message: "无法远程使用触控 ID。"
        )
        let notice = try XCTUnwrap(RemoteWindowProxyHub.authNotice(for: banner, working: false, error: nil))
        XCTAssertEqual(notice.title, "Studio 需要验证身份")
        XCTAssertFalse(notice.shouldDimScreen, "系统验证框停在底部卡片，不压暗整幅画面以便看清远端提示")
        XCTAssertNotNil(notice.form)
        XCTAssertNotNil(notice.form?.cancelButton, "验证条需带取消请求按钮")
        XCTAssertFalse(RemoteWindowProxyHub.forwardsInput(lock: notice), "验证条出现时接管键盘，密码走解封 Keybag 通道而不直通 coreautha")

        let errored = try XCTUnwrap(RemoteWindowProxyHub.authNotice(for: banner, working: false, error: "密码不对"))
        XCTAssertEqual(errored.message, "密码不对")
        XCTAssertEqual(RemoteWindowProxyHub.authNotice(for: banner, working: true, error: nil)?.working, true)

        let caption = try XCTUnwrap(RemoteWindowProxyHub.authNotice(for: .caption("旁观中"), working: false, error: nil))
        XCTAssertNil(caption.form)
        XCTAssertFalse(caption.shouldDimScreen)
        XCTAssertTrue(RemoteWindowProxyHub.forwardsInput(lock: caption))
        XCTAssertNil(RemoteWindowProxyHub.authNotice(for: .none, working: false, error: nil))
    }
}
