import CoreGraphics
import XCTest
@testable import uTerm

/// 手机输入到 CGEvent 的映射。只验纯函数，不 post 事件；滚动 phase 见 `RemoteDesktopFlowTests`。
final class RemoteEventInjectorMappingTests: XCTestCase {

    func testEveryButtonMapsToItsOwnDownAndUp() {
        let cases: [(RemoteMouseButton, CGEventType, CGEventType, CGMouseButton)] = [
            (.left, .leftMouseDown, .leftMouseUp, .left),
            (.right, .rightMouseDown, .rightMouseUp, .right),
            (.other, .otherMouseDown, .otherMouseUp, .center),
        ]
        for (button, down, up, cgButton) in cases {
            XCTAssertEqual(RemoteEventInjector.buttonEvent(button, down: true).0, down)
            XCTAssertEqual(RemoteEventInjector.buttonEvent(button, down: false).0, up)
            XCTAssertEqual(RemoteEventInjector.buttonEvent(button, down: true).1, cgButton)
            XCTAssertEqual(RemoteEventInjector.buttonEvent(button, down: false).1, cgButton)
        }
    }

    func testEachModifierMapsToItsOwnFlag() {
        let cases: [(RemoteKeyModifiers, CGEventFlags)] = [
            (.shift, .maskShift),
            (.control, .maskControl),
            (.option, .maskAlternate),
            (.command, .maskCommand),
            (.capsLock, .maskAlphaShift),
            (.function, .maskSecondaryFn),
        ]
        for (modifier, flag) in cases {
            XCTAssertEqual(RemoteEventInjector.flags(modifier), flag)
        }
        XCTAssertEqual(RemoteEventInjector.flags([]), [])
    }

    func testModifiersCombine() {
        XCTAssertEqual(RemoteEventInjector.flags([.command, .shift]), [.maskCommand, .maskShift])
    }

    /// ⌃← 切换桌面在系统里登记成 ⌃fn←：方向键事件要留着 `CGEvent` 自带的 fn 与小键盘标志。
    func testArrowKeysKeepTheirIntrinsicFunctionAndKeypadFlags() throws {
        let source = CGEventSource(stateID: .hidSystemState)
        let arrow = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: RemoteKeyMap.Key.left, keyDown: true))
        XCTAssertEqual(RemoteEventInjector.keyFlags(intrinsic: arrow.flags, modifiers: .control),
                       [.maskControl, .maskSecondaryFn, .maskNumericPad])
        let letter = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: RemoteKeyMap.Key.v, keyDown: true))
        XCTAssertEqual(RemoteEventInjector.keyFlags(intrinsic: letter.flags, modifiers: .command), [.maskCommand])
    }

    func testIntrinsicFlagsNeverAddModifiers() {
        let intrinsic: CGEventFlags = [.maskSecondaryFn, .maskNumericPad, .maskShift, .maskNonCoalesced]
        XCTAssertEqual(RemoteEventInjector.keyFlags(intrinsic: intrinsic, modifiers: []),
                       [.maskSecondaryFn, .maskNumericPad], "修饰键只来自手机")
    }

    // MARK: - 一次按键成组（macOS 27）

    private func makeInjector() -> RemoteEventInjector {
        RemoteEventInjector(display: RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 500),
                                                          pixelWidth: 2000, pixelHeight: 1000))
    }

    private func button(_ button: RemoteMouseButton = .left, down: Bool, clicks: UInt8 = 1,
                        modifiers: RemoteKeyModifiers = []) -> RemoteDesktopInput {
        .button(button, down: down, clickCount: clicks, x: 0.5, y: 0.5, modifiers: modifiers)
    }

    private func number(_ event: CGEvent?) -> Int64? {
        event?.getIntegerValueField(.mouseEventNumber)
    }

    func testClickDownAndUpShareOneEventNumber() throws {
        let injector = makeInjector()
        let down = try XCTUnwrap(injector.mouseEvent(for: button(down: true)))
        let up = try XCTUnwrap(injector.mouseEvent(for: button(down: false)))
        XCTAssertEqual(down.type, .leftMouseDown)
        XCTAssertEqual(up.type, .leftMouseUp)
        XCTAssertNotEqual(number(down), 0, "编号 0 等于没设，交给系统逐个分配")
        XCTAssertEqual(number(down), number(up), "抬起要和这次按下同号，macOS 27 才把它当成这次按键的结束")
    }

    func testDragCarriesThePressNumberClickStateAndModifiers() throws {
        let injector = makeInjector()
        let down = injector.mouseEvent(for: button(down: true, clicks: 2, modifiers: .shift))
        let drag = try XCTUnwrap(injector.mouseEvent(for: .move(x: 0.6, y: 0.5)))
        let up = injector.mouseEvent(for: button(down: false, clicks: 2, modifiers: .shift))
        XCTAssertEqual(drag.type, .leftMouseDragged)
        XCTAssertEqual(number(drag), number(down))
        XCTAssertEqual(number(up), number(down))
        XCTAssertEqual(drag.getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertTrue(drag.flags.contains(.maskShift), "按着 Shift 拖选时拖动事件也要带 Shift")
    }

    func testEachNewPressGetsANewNumber() {
        let injector = makeInjector()
        let first = number(injector.mouseEvent(for: button(down: true)))
        _ = injector.mouseEvent(for: button(down: false))
        let second = number(injector.mouseEvent(for: button(down: true)))
        XCTAssertNotEqual(first, second)
    }

    func testPointerMoveWithoutButtonIsPlainMove() throws {
        let injector = makeInjector()
        _ = injector.mouseEvent(for: button(down: true))
        _ = injector.mouseEvent(for: button(down: false))
        let move = try XCTUnwrap(injector.mouseEvent(for: .move(x: 0.2, y: 0.2)))
        XCTAssertEqual(move.type, .mouseMoved)
    }

    func testSecondButtonDuringDragKeepsTheFirstPressNumber() {
        let injector = makeInjector()
        let down = number(injector.mouseEvent(for: button(down: true)))
        let rightDown = number(injector.mouseEvent(for: button(.right, down: true)))
        _ = injector.mouseEvent(for: button(.right, down: false))
        let drag = number(injector.mouseEvent(for: .move(x: 0.7, y: 0.5)))
        let up = number(injector.mouseEvent(for: button(down: false)))
        XCTAssertEqual(rightDown, down)
        XCTAssertEqual(drag, down)
        XCTAssertEqual(up, down)
    }

    func testNonMouseInputHasNoMouseEvent() {
        XCTAssertNil(makeInjector().mouseEvent(for: .text("a")))
    }

    /// 滚动增量来自手机：非有限值或超出 Int32 的值转换时会让整个 App 崩掉。
    func testScrollDeltaIsClampedBeforeIntConversion() {
        XCTAssertEqual(RemoteEventInjector.clampScroll(.nan), 0)
        XCTAssertEqual(RemoteEventInjector.clampScroll(.infinity), 0)
        XCTAssertEqual(RemoteEventInjector.clampScroll(-.infinity), 0)
        XCTAssertEqual(RemoteEventInjector.clampScroll(1e10), 100_000)
        XCTAssertEqual(RemoteEventInjector.clampScroll(-1e10), -100_000)
        XCTAssertEqual(RemoteEventInjector.clampScroll(12.5), 12.5)
    }

    // MARK: - 全局滚轮不回拽宿主机鼠标 & 惯性阶段抢鼠接管

    func testGlobalScrollDoesNotOverwriteEventLocationAndHostMouseInterruptsMomentum() throws {
        final class Box: @unchecked Sendable {
            var cursor = CGPoint(x: 420, y: 310)
            var clock: UInt64 = 1_000_000_000
            var posted: [CGEvent] = []
        }
        let box = Box()
        // 用一段远离真实桌面的坐标框，确保若 `event.location = location` 被误写，立刻与系统真实光标区分开。
        let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: -50_000, y: -40_000, width: 1000, height: 500),
                                           pixelWidth: 2000, pixelHeight: 1000)
        let injector = RemoteEventInjector(
            display: display,
            currentCursor: { box.cursor },
            now: { box.clock },
            hidPost: { box.posted.append($0) })

        // 1. 远端先移过指针（内部 `location` = (-49_500, -39_750)），过了飞行窗口后开始双指滚动：
        injector.inject(.move(x: 0.5, y: 0.5))
        box.posted.removeAll()
        box.clock += 200_000_000

        injector.inject(.scroll(dx: 0, dy: 0, phase: .began))
        injector.inject(.scroll(dx: 0, dy: -24, phase: .changed))
        injector.inject(.scroll(dx: 0, dy: 0, phase: .ended))
        injector.inject(.scroll(dx: 0, dy: 0, phase: .momentumBegan))
        injector.inject(.scroll(dx: 0, dy: -18, phase: .momentum))

        XCTAssertEqual(box.posted.count, 5)
        for event in box.posted {
            XCTAssertNotEqual(event.location.x, -49_500, "全局滚轮事件绝不能把 event.location 覆写成旧坐标（否则会清掉 0x10 标记回拽宿主机鼠标）")
            XCTAssertNotEqual(event.location.y, -39_750)
        }

        // 2. 惯性阶段宿主机实体鼠标挪动超过阈值（抢回鼠标）：应立刻补一帧零增量 momentumEnded，并吞掉后续惯性尾流。
        box.posted.removeAll()
        box.cursor = CGPoint(x: 445, y: 330)
        injector.inject(.scroll(dx: 0, dy: -15, phase: .momentum))
        injector.inject(.scroll(dx: 0, dy: -12, phase: .momentum))
        injector.inject(.scroll(dx: 0, dy: 0, phase: .momentumEnded))

        XCTAssertEqual(box.posted.count, 1, "宿主机抢鼠后只补一帧 momentumEnded，后续远端惯性帧全部截断")
        let endEvent = try XCTUnwrap(box.posted.first)
        XCTAssertEqual(endEvent.getIntegerValueField(.scrollWheelEventMomentumPhase), 3)
        XCTAssertEqual(endEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
        XCTAssertEqual(endEvent.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), 0)

        // 3. 下一轮新的双指滚动照常恢复。
        box.posted.removeAll()
        injector.inject(.scroll(dx: 0, dy: 0, phase: .began))
        injector.inject(.scroll(dx: 0, dy: -10, phase: .changed))
        XCTAssertEqual(box.posted.count, 2)
    }

    // MARK: - 编号段

    /// `mouseEventNumber` 实际只存有符号 16 位：各段的号写进事件再读回来必须原样，四段互不重叠。
    /// 回归：过系统验证框（`1 << 30` 起）和窗口模式垫的那一下（`1 << 40` 起）写进去被截成 1、2、3…，和人的远程桌面撞号。
    func testEveryNumberBandSurvivesTheEventFieldAndStaysDisjoint() throws {
        let probe = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                          mouseCursorPosition: .zero, mouseButton: .left))
        var ranges: [ClosedRange<Int64>] = []
        for band in RemoteMouseEventNumber.allCases {
            var seen: [Int64] = []
            for ordinal in [1, 2, RemoteMouseEventNumber.bandSize - 1, RemoteMouseEventNumber.bandSize, 1 << 20] {
                let value = band.number(Int64(ordinal))
                probe.setIntegerValueField(.mouseEventNumber, value: value)
                XCTAssertEqual(probe.getIntegerValueField(.mouseEventNumber), value, "\(band) 第 \(ordinal) 个号被截断")
                XCTAssertNotEqual(value, 0, "编号 0 等于没设")
                seen.append(value)
            }
            XCTAssertEqual(band.number(RemoteMouseEventNumber.bandSize), band.number(1), "到头回绕到段首")
            ranges.append(seen.min()!...seen.max()!)
        }
        for (i, a) in ranges.enumerated() {
            for b in ranges[(i + 1)...] { XCTAssertFalse(a.overlaps(b), "\(a) 与 \(b) 重叠") }
        }
    }

    func testDesktopInjectorNumbersStartAtOneInItsBand() throws {
        let injector = makeInjector()
        let first = try XCTUnwrap(injector.mouseEvent(for: button(down: true)))
        _ = injector.mouseEvent(for: button(down: false))
        let second = try XCTUnwrap(injector.mouseEvent(for: button(down: true)))
        XCTAssertEqual(number(first), RemoteMouseEventNumber.desktop.number(1))
        XCTAssertEqual(number(second), RemoteMouseEventNumber.desktop.number(2))
    }
}
