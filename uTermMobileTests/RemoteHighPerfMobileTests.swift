import CryptoKit
import Network
import UIKit
import XCTest
@testable import uTermMobile

/// 手机端高性能力升级项测试：
/// 1. `SecureInput` 密码框同步：切安全键盘、清空正在组的字与听写尾部缓冲、密码字符不在本机留尾；
/// 2. 远端系统光标图案在触控板画布上的切换与回退。
@MainActor
final class RemoteHighPerfMobileTests: XCTestCase {
    func testSecureInputClearsCompositionAndTailAndPreventsTailRetention() {
        let view = RemoteKeyInputView()
        view.languageOverride = "zh-Hans"
        var sent: [RemoteDesktopInput] = []
        view.send = { sent.append($0) }

        view.setMarkedText("mi", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertNotNil(view.markedTextRange)

        view.secureInput = true
        XCTAssertTrue(view.isSecureTextEntry)
        XCTAssertNil(view.markedTextRange, "进入密码框安全输入态时应立即清掉未上屏的组字")

        view.languageOverride = "en-US"
        view.insertText("a")
        let fullRange = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument)!
        XCTAssertEqual(view.text(in: fullRange), "", "密码输入态下不能把已打出的字符留在本地 tail 缓冲里")
        XCTAssertEqual(sent.count, 2, "英文字符按按键直发（按下+抬起）")

        view.secureInput = false
        XCTAssertFalse(view.isSecureTextEntry)
    }

    /// 整机的安全输入开关不等于正在输密码：只有锁屏上、或屏上有要密码的系统框时才换密码键盘。
    func testPasswordKeyboardNeedsMoreThanTheMacWideSecureInputSwitch() {
        func state(locked: Bool = false, secure: Bool?, prompt: Bool = false) -> RemoteDesktopScreenState {
            RemoteDesktopScreenState(locked: locked, curtained: false, unlockAvailable: true,
                                     authPrompt: prompt ? RemoteDesktopAuthPrompt(id: 7, kind: .authorization) : nil,
                                     secureInput: secure)
        }
        XCTAssertFalse(state(secure: true).expectsPassword, "后台的密码管理器、终端的「安全键盘输入」也会打开它")
        XCTAssertTrue(state(locked: true, secure: true).expectsPassword, "锁屏密码框")
        XCTAssertTrue(state(secure: true, prompt: true).expectsPassword, "系统密码框")
        XCTAssertFalse(state(secure: nil, prompt: true).expectsPassword, "框还停在触控 ID 那一页")
        XCTAssertFalse(state(secure: nil).expectsPassword)
    }

    func testRemoteCursorImageRendersAndFallsBackCleanly() throws {
        let identity = RemoteIdentityStore(role: .hosts, storage: RemoteMemoryStorage())
        let client = RemoteMacClient(macName: "测试 Mac",
                                     endpoint: .hostPort(host: "127.0.0.1", port: 9),
                                     identity: identity)
        let session = RemoteDesktopSession(client: client, maxWidth: 1280, maxHeight: 800, cursorImages: true)
        let canvas = RemoteDesktopCanvasView(session: session, keys: RemoteDesktopKeyState())
        defer { canvas.teardown() }
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 300)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 24))
        let png = renderer.pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 7, y: 0, width: 2, height: 24))
        }
        let cursor = RemoteDesktopCursorImage(png: png, width: 16, height: 24, hotX: 8, hotY: 12)
        canvas.updateCursorImage(cursor)
        canvas.updateCursorImage(nil)
    }
}
