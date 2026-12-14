import CoreGraphics
import XCTest
@testable import uTermMobile

/// Provider 查看器里两处纯换算：远程桌面键盘的输入怎么翻成 `input-v1` 的按键与文字，画面怎么摆、触摸点怎么归一化。
final class ProviderViewerInputTests: XCTestCase {
    private func target(_ features: [String]) -> ProviderTarget {
        ProviderTarget(id: "t", kind: "ios-vm", name: "VM", privilege: "control", features: features,
                       availability: .ready)
    }

    func testModifiedKeyExpandsIntoModifierPresses() {
        let keyboard = target(["keyboard"])
        let c: UInt16 = 0x08
        let down = ProviderKeyBridge.messages(for: .key(code: c, down: true, modifiers: [.command, .shift]),
                                              target: keyboard)
        XCTAssertEqual(down, [.key(0x38, down: true), .key(0x37, down: true), .key(c, down: true)])
        let up = ProviderKeyBridge.messages(for: .key(code: c, down: false, modifiers: [.command, .shift]),
                                            target: keyboard)
        XCTAssertEqual(up, [.key(c, down: false), .key(0x37, down: false), .key(0x38, down: false)])
    }

    func testCapsLockIsNotPressed() {
        XCTAssertEqual(ProviderKeyBridge.modifierKeys([.capsLock, .function]), [])
    }

    func testTextOnlyTargetTurnsReturnIntoText() {
        let textOnly = target(["touch", "text"])
        XCTAssertEqual(ProviderKeyBridge.messages(for: .key(code: RemoteKeyMap.Key.returnKey, down: true, modifiers: []),
                                                  target: textOnly), [.text("\n")])
        XCTAssertEqual(ProviderKeyBridge.messages(for: .key(code: RemoteKeyMap.Key.returnKey, down: false, modifiers: []),
                                                  target: textOnly), [])
        XCTAssertEqual(ProviderKeyBridge.messages(for: .key(code: 0x00, down: true, modifiers: []), target: textOnly), [])
        XCTAssertEqual(ProviderKeyBridge.messages(for: .text("你好"), target: textOnly), [.text("你好")])
    }

    func testPointerInputFromKeyboardIsIgnored() {
        XCTAssertEqual(ProviderKeyBridge.messages(for: .move(x: 0.5, y: 0.5), target: target(["keyboard"])), [])
    }

    func testPictureIsCenteredWithLetterbox() {
        let frame = ProviderCanvasView.fit(CGSize(width: 1000, height: 2000), in: CGRect(x: 0, y: 0, width: 400, height: 400))
        XCTAssertEqual(frame, CGRect(x: 100, y: 0, width: 200, height: 400))
        XCTAssertEqual(ProviderCanvasView.fit(nil, in: CGRect(x: 0, y: 0, width: 400, height: 400)), .zero)
    }

    func testUnitCoordinatesAreRelativeToThePicture() {
        let picture = CGRect(x: 100, y: 0, width: 200, height: 400)
        XCTAssertEqual(ProviderCanvasView.unit(CGPoint(x: 100, y: 0), in: picture), CGPoint(x: 0, y: 0))
        XCTAssertEqual(ProviderCanvasView.unit(CGPoint(x: 200, y: 100), in: picture), CGPoint(x: 0.5, y: 0.25))
        XCTAssertEqual(ProviderCanvasView.unit(CGPoint(x: 350, y: 500), in: picture), CGPoint(x: 1, y: 1))
    }
}
