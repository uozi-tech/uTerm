import XCTest
@testable import uTerm

/// 远程桌面的输入 → `input-v1`。画布与键盘是远程桌面的那一套，Provider 的目标靠这一层听懂它们。
final class ProviderDesktopInputTests: XCTestCase {
    private typealias Output = ProviderDesktopInputTranslator.Output

    private func pointer(keys: Bool = true, text: Bool = false) -> ProviderDesktopInputTranslator {
        ProviderDesktopInputTranslator(profile: .pointer, acceptsKeys: keys, acceptsText: text)
    }

    private func touch(keys: Bool = false, text: Bool = true) -> ProviderDesktopInputTranslator {
        ProviderDesktopInputTranslator(profile: .touch, acceptsKeys: keys, acceptsText: text)
    }

    private func key(_ code: String, _ down: Bool) -> Output { .message(.key(code: code, down: down)) }

    func testPointerMovesClicksAndScrollsWithTheBrowserSign() {
        var translator = pointer()
        XCTAssertEqual(translator.translate(.move(x: 0.25, y: 0.75)), [.message(.move(x: 0.25, y: 0.75))])
        XCTAssertEqual(translator.translate(.button(.right, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: [])),
                       [.message(.button(.right, down: true, x: 0.5, y: 0.5))])
        XCTAssertEqual(translator.translate(.button(.other, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: [])),
                       [.message(.button(.middle, down: false, x: 0.5, y: 0.5))])
        XCTAssertEqual(translator.translate(.scroll(dx: 3, dy: -12, phase: .changed)),
                       [.message(.wheel(dx: -3, dy: 12, x: 0.5, y: 0.5))],
                       "AppKit 的滚动量与浏览器的符号相反；位置是指针最后在的地方")
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: 0, phase: .ended)), [])
        XCTAssertEqual(translator.translate(.text("你好")), [.paste("你好")], "指针档的文字经对方的剪贴板")
    }

    func testModifiersCarriedOnAKeyArePressedAroundIt() {
        var translator = pointer()
        XCTAssertEqual(translator.translate(.key(code: 0x08, down: true, modifiers: [.command, .shift])),
                       [key("ShiftLeft", true), key("MetaLeft", true), key("KeyC", true)])
        XCTAssertEqual(translator.translate(.key(code: 0x08, down: true, modifiers: [.command, .shift])),
                       [key("KeyC", true)], "按住重复时不再补一次修饰键")
        XCTAssertEqual(translator.translate(.key(code: 0x08, down: false, modifiers: [.command, .shift])),
                       [key("KeyC", false), key("MetaLeft", false), key("ShiftLeft", false)])
        XCTAssertEqual(translator.translate(.key(code: 0x00, down: true, modifiers: [.capsLock, .function])),
                       [key("KeyA", true)], "大写锁定与 fn 不补")
    }

    func testModifiersReallyHeldAreNotPressedAgain() {
        var translator = pointer()
        // Mac 的画布把修饰键本身也当按键发。
        XCTAssertEqual(translator.translate(.key(code: 0x37, down: true, modifiers: [.command])), [key("MetaLeft", true)])
        XCTAssertEqual(translator.translate(.key(code: 0x08, down: true, modifiers: [.command])), [key("KeyC", true)])
        XCTAssertEqual(translator.translate(.key(code: 0x08, down: false, modifiers: [.command])), [key("KeyC", false)])
        XCTAssertEqual(translator.translate(.key(code: 0x36, down: true, modifiers: [.command])), [key("MetaRight", true)])
        XCTAssertEqual(translator.translate(.key(code: 0x37, down: false, modifiers: [.command])), [key("MetaLeft", false)])
        XCTAssertEqual(translator.translate(.key(code: 0x00, down: true, modifiers: [.command, .option])),
                       [key("AltLeft", true), key("KeyA", true)], "右边那颗 ⌘ 还按着，只补 ⌥")
    }

    func testModifiedClickLendsTheModifierUntilTheButtonIsReleased() {
        var translator = pointer()
        XCTAssertEqual(translator.translate(.button(.left, down: true, clickCount: 1, x: 0.1, y: 0.2, modifiers: [.command])),
                       [key("MetaLeft", true), .message(.button(.left, down: true, x: Double(Float(0.1)), y: Double(Float(0.2))))])
        XCTAssertEqual(translator.translate(.button(.left, down: false, clickCount: 1, x: 0.1, y: 0.2, modifiers: [.command])),
                       [.message(.button(.left, down: false, x: Double(Float(0.1)), y: Double(Float(0.2)))), key("MetaLeft", false)])
    }

    func testTextOnlyTargetTurnsReturnIntoText() {
        var translator = touch()
        XCTAssertEqual(translator.translate(.key(code: RemoteKeyMap.Key.returnKey, down: true, modifiers: [])),
                       [.message(.text("\n"))])
        XCTAssertEqual(translator.translate(.key(code: RemoteKeyMap.Key.returnKey, down: false, modifiers: [])), [])
        XCTAssertEqual(translator.translate(.key(code: RemoteKeyMap.Key.space, down: true, modifiers: [.command])), [],
                       "带 ⌘ 的不是在打字")
        XCTAssertEqual(translator.translate(.key(code: 0x00, down: true, modifiers: [])), [])
        XCTAssertEqual(translator.translate(.text("hi")), [.message(.text("hi"))], "触摸档的文字直接输入")
    }

    func testLeftButtonIsAFingerAndHoverSendsNothing() {
        var translator = touch()
        XCTAssertEqual(translator.translate(.move(x: 0.5, y: 0.5)), [], "没有手指按着时没有指针可动")
        XCTAssertEqual(translator.translate(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: [])),
                       [.message(.touch(.down, x: 0.5, y: 0.5))])
        XCTAssertEqual(translator.translate(.move(x: 0.5, y: 0.25)), [.message(.touch(.move, x: 0.5, y: 0.25))])
        XCTAssertEqual(translator.translate(.button(.right, down: true, clickCount: 1, x: 0.5, y: 0.25, modifiers: [])), [])
        XCTAssertEqual(translator.translate(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.25, modifiers: [])),
                       [.message(.touch(.up, x: 0.5, y: 0.25))])
        XCTAssertEqual(translator.translate(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.25, modifiers: [])), [],
                       "没按下过的抬起不发")
    }

    func testScrollBecomesAOneFingerDrag() {
        var translator = touch()
        let display = CGSize(width: 400, height: 800)
        _ = translator.translate(.move(x: 0.5, y: 0.5))
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: -100, phase: .began), display: display),
                       [.message(.touch(.down, x: 0.5, y: 0.5)), .message(.touch(.move, x: 0.5, y: 0.375))])
        XCTAssertEqual(translator.translate(.scroll(dx: 50, dy: -100, phase: .changed), display: display),
                       [.message(.touch(.move, x: 0.625, y: 0.25))])
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: 0, phase: .ended), display: display),
                       [.message(.touch(.up, x: 0.625, y: 0.25))])
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: -30, phase: .momentum), display: display), [],
                       "惯性由目标自己在手指抬起后续上")
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: 100, phase: .none), display: display),
                       [.message(.touch(.down, x: 0.5, y: 0.5)), .message(.touch(.move, x: 0.5, y: 0.625)),
                        .message(.touch(.up, x: 0.5, y: 0.625))],
                       "不带阶段的滚轮一格就是一次完整的拖动")
    }

    func testALongScrollLiftsAtTheEdgeAndStartsOver() {
        var translator = touch()
        let display = CGSize(width: 400, height: 800)
        _ = translator.translate(.move(x: 0.5, y: 0.5))
        _ = translator.translate(.scroll(dx: 0, dy: -200, phase: .began), display: display)
        let out = translator.translate(.scroll(dx: 0, dy: -200, phase: .changed), display: display)
        XCTAssertEqual(out, [.message(.touch(.up, x: 0.5, y: 0.25)), .message(.touch(.down, x: 0.5, y: 0.5)),
                             .message(.touch(.move, x: 0.5, y: 0.25))])
    }

    func testARealFingerEndsTheScrollAndResetForgetsEverything() {
        var translator = touch()
        _ = translator.translate(.move(x: 0.5, y: 0.5))
        _ = translator.translate(.scroll(dx: 0, dy: -84.4, phase: .began))
        let pressed = translator.translate(.button(.left, down: true, clickCount: 1, x: 0.2, y: 0.2, modifiers: []))
        XCTAssertEqual(pressed.count, 2, "先抬起滚动的那根手指，再按下真的这一根")
        XCTAssertEqual(pressed.last, .message(.touch(.down, x: Double(Float(0.2)), y: Double(Float(0.2)))))
        XCTAssertEqual(translator.translate(.scroll(dx: 0, dy: -10, phase: .changed)), [], "手指按着时不滚")
        translator.reset()
        XCTAssertEqual(translator.translate(.move(x: 0.3, y: 0.3)), [], "那一头已经放开了：不再当手指还按着")
    }
}
