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

    // MARK: - 滚轮线单位与时间戳保真

    /// 回归：传统离散滚轮鼠标（`precise == false`）必须合成为原生 `isContinuous = 0`（线单位）`CGEvent`，
    /// 保住 `0.1` 行等 16.16 定点小数加速刻度与 `hasPreciseScrollingDeltas == false`，使 WebKit / Chromium 走 40px 行高与平滑惯性、
    /// AppKit 走 `verticalLineScroll` 与离散平滑动画、终端走多行步进，而不是被压扁成 10px 甚至 0px 的假触控板事件。
    func testDiscreteMouseWheelSynthesizesNativeLineEventsWithFractionalPrecision() throws {
        final class Box: @unchecked Sendable {
            var posted: [CGEvent] = []
        }
        let box = Box()
        let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                           pixelWidth: 2880, pixelHeight: 1800)
        let injector = RemoteEventInjector(display: display, hidPost: { box.posted.append($0) })

        injector.inject(.scroll(dx: 0, dy: -0.1, phase: .none, precise: false, timestampNanos: 1_000_000_000))
        injector.inject(.scroll(dx: 0.25, dy: -2.4, phase: .none, precise: false, timestampNanos: 1_016_000_000))

        XCTAssertEqual(box.posted.count, 2)

        let slow = try XCTUnwrap(NSEvent(cgEvent: box.posted[0]))
        XCTAssertFalse(slow.hasPreciseScrollingDeltas, "离散滚轮必须保持 hasPreciseScrollingDeltas == false")
        XCTAssertEqual(box.posted[0].getIntegerValueField(.scrollWheelEventIsContinuous), 0)
        XCTAssertEqual(box.posted[0].getIntegerValueField(.scrollWheelEventDeltaAxis1), -1, "非零慢滚整行字段至少 ±1")
        XCTAssertEqual(slow.deltaY, -0.1, accuracy: 0.001)
        XCTAssertEqual(slow.scrollingDeltaY, -0.1, accuracy: 0.001)

        let fast = try XCTUnwrap(NSEvent(cgEvent: box.posted[1]))
        XCTAssertFalse(fast.hasPreciseScrollingDeltas)
        XCTAssertEqual(box.posted[1].getIntegerValueField(.scrollWheelEventDeltaAxis1), -3)
        XCTAssertEqual(box.posted[1].getIntegerValueField(.scrollWheelEventDeltaAxis2), 1)
        XCTAssertEqual(fast.scrollingDeltaY, -2.4, accuracy: 0.001)
        XCTAssertEqual(fast.scrollingDeltaX, 0.25, accuracy: 0.001)
        XCTAssertEqual(box.posted[1].timestamp - box.posted[0].timestamp, 16_000_000)
    }

    /// 回归：Magic Mouse / 触控板 50ms 快速拨动被管道 / `MainActor` / TCP 合并到同一毫秒送达，或 `.ended` 被抖动拖慢 90ms 时，
    /// 全局通道与独立窗口通道（`RemoteWindowInputTarget`）都必须严格保持源事件的相对时间间隔，不让 `NSScrollingAnimator` 算错脱手初速度。
    func testScrollTimestampsPreserveExactClientCadenceAcrossBatchingAndWindowTarget() throws {
        final class Box: @unchecked Sendable {
            var hostClock: UInt64 = 10_000_000_000
            var globalEvents: [CGEvent] = []
            var windowEvents: [CGEvent] = []
        }
        let box = Box()
        let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let display = RemoteDesktopDisplay(id: 1, bounds: bounds, pixelWidth: 1600, pixelHeight: 1200)
        let entry = RemoteDesktopWindows.Entry(id: 42, pid: 999, app: "Safari", title: "Doc",
                                               bounds: bounds, layer: 0, alpha: 1)
        let target = RemoteWindowInputTarget(
            windowID: 42, pid: 999, isFront: true, source: nil,
            hooks: .init(windows: { _ in [entry] }, window: { _ in entry },
                         post: { ev, _ in box.windowEvents.append(ev) },
                         setWindowLocation: { _, _ in },
                         now: { box.hostClock }, sleep: { _ in }))

        let globalInjector = RemoteEventInjector(
            display: display, currentCursor: { CGPoint(x: 400, y: 300) },
            now: { box.hostClock }, hidPost: { box.globalEvents.append($0) })
        let windowInjector = RemoteEventInjector(
            display: display, windowTarget: target, alwaysUsesWindowTarget: true,
            now: { box.hostClock }, hidPost: { _ in })

        // 模拟主控端开机 50s 处的一记 Magic Mouse 快速拨动（间隔 17ms / 16ms / 17ms / 0ms），前 4 帧在同一宿主机时刻到达，`.ended` 晚到 90ms：
        let clientBase: UInt64 = 50_000_000_000
        let flick: [(Float, RemoteScrollPhase, UInt64, UInt64)] = [
            (-3, .began, clientBase, 0),
            (-47, .changed, clientBase + 17_000_000, 0),
            (-85, .changed, clientBase + 33_000_000, 0),
            (-118, .changed, clientBase + 50_000_000, 0),
            (0, .ended, clientBase + 50_000_000, 90_000_000),
            (-144, .momentumBegan, clientBase + 66_000_000, 16_000_000),
        ]

        for injector in [globalInjector, windowInjector] {
            box.hostClock = 10_000_000_000
            for (dy, phase, clientTS, hostAdvance) in flick {
                box.hostClock += hostAdvance
                injector.inject(.scroll(dx: 0, dy: dy, phase: phase, precise: true, timestampNanos: clientTS))
            }
        }

        for events in [box.globalEvents, box.windowEvents] {
            XCTAssertEqual(events.count, 6)
            XCTAssertEqual(events[1].timestamp - events[0].timestamp, 17_000_000)
            XCTAssertEqual(events[2].timestamp - events[1].timestamp, 16_000_000)
            XCTAssertEqual(events[3].timestamp - events[2].timestamp, 17_000_000)
            XCTAssertEqual(events[4].timestamp - events[3].timestamp, 0, "网络晚到 90ms 的 .ended 不能把时间差拉大导致惯性清零")
            XCTAssertEqual(events[5].timestamp - events[4].timestamp, 16_000_000)
        }
    }

    /// 回归：Magic Mouse 惯性滑行期间主控端自己挪动鼠标（而 `WindowServer` 真实光标被屏幕边缘夹住与 `currentLocation` 有偏差）时，
    /// 飞行窗口过后必须重新对齐 `liveCursor`，不能误判成宿主机抢鼠而掐断远端惯性；之后宿主机真动鼠标仍能立即截断。
    func testRemotePointerMoveDuringMomentumResyncsLiveCursorWithoutKillingInertia() throws {
        final class Box: @unchecked Sendable {
            var cursor = CGPoint(x: 420, y: 310)
            var clock: UInt64 = 1_000_000_000
            var posted: [CGEvent] = []
        }
        let box = Box()
        let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: -50_000, y: -40_000, width: 1000, height: 500),
                                           pixelWidth: 2000, pixelHeight: 1000)
        let injector = RemoteEventInjector(
            display: display, currentCursor: { box.cursor },
            now: { box.clock }, hidPost: { box.posted.append($0) })

        injector.inject(.scroll(dx: 0, dy: 0, phase: .began))
        injector.inject(.scroll(dx: 0, dy: -40, phase: .changed))
        injector.inject(.scroll(dx: 0, dy: 0, phase: .ended))
        injector.inject(.scroll(dx: 0, dy: -50, phase: .momentumBegan))

        // 主控端在惯性中途轻移 Magic Mouse：内部 `currentLocation` 落在 (-49_400, -39_750)，真实光标在 (432, 315)
        injector.inject(.move(x: 0.6, y: 0.5))
        box.cursor = CGPoint(x: 432, y: 315)
        box.clock += 80_000_000 // 越过 50ms 飞行窗口
        box.posted.removeAll()

        injector.inject(.scroll(dx: 0, dy: -45, phase: .momentum))
        injector.inject(.scroll(dx: 0, dy: -40, phase: .momentum))
        XCTAssertEqual(box.posted.count, 2, "主控端自己移动鼠标不能误杀惯性")
        XCTAssertEqual(box.posted[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -45)
        XCTAssertEqual(box.posted[1].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), -40)

        // 随后宿主机实体鼠标在无远端移动的情况下挪走：仍立即截断并补发 momentumEnded
        box.posted.removeAll()
        box.cursor = CGPoint(x: 460, y: 340)
        injector.inject(.scroll(dx: 0, dy: -35, phase: .momentum))
        XCTAssertEqual(box.posted.count, 1)
        XCTAssertEqual(box.posted[0].getIntegerValueField(.scrollWheelEventMomentumPhase), 3)
        XCTAssertEqual(box.posted[0].getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 0)
    }

    /// 回归：单窗口全局 HID 模式（`uTermWindowProxy`）下，未先点击就直接按快捷键、打字或粘贴时，
    /// 必须在按下前调用 `keyGuard` 确保目标窗口在宿主机处于焦点；松开按键不触发 `keyGuard`；独立键鼠模式不触发 `keyGuard`。
    func testGlobalWindowKeyboardAndPasteInvokeKeyGuardOnlyOnKeyPressAndNotInIndependentMode() {
        final class Counter: @unchecked Sendable {
            var keyGuards = 0
            var posted: [CGEvent] = []
        }
        let counter = Counter()
        let winDisplay = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 100, y: 100, width: 800, height: 600),
                                              pixelWidth: 1600, pixelHeight: 1200, windowID: 42)
        let globalInjector = RemoteEventInjector(
            display: winDisplay,
            windowTarget: nil,
            alwaysUsesWindowTarget: false,
            keyGuard: { counter.keyGuards += 1 },
            hidPost: { counter.posted.append($0) }
        )

        globalInjector.inject(.key(code: 0x37, down: true, modifiers: .command))
        globalInjector.inject(.key(code: 0x08, down: true, modifiers: .command))
        globalInjector.inject(.key(code: 0x08, down: false, modifiers: .command))
        globalInjector.inject(.key(code: 0x37, down: false, modifiers: []))
        XCTAssertEqual(counter.keyGuards, 2, "两次按下检查焦点，两次抬起绝不阻塞")

        globalInjector.inject(.text("ok"))
        XCTAssertEqual(counter.keyGuards, 3, "Unicode 文本注入前同样检查焦点")

        // 同进程兄弟窗口判定：菜单（layer != 0）与小于 85% 的附属 sheet 不算阻挡，全尺寸并列文档窗口才算阻挡。
        let main = RemoteDesktopWindows.Entry(id: 42, pid: 777, app: "Chrome", title: "A",
                                              bounds: CGRect(x: 100, y: 100, width: 1000, height: 700), layer: 0, alpha: 1)
        let menu = RemoteDesktopWindows.Entry(id: 43, pid: 777, app: "Chrome", title: "",
                                              bounds: CGRect(x: 150, y: 150, width: 240, height: 300), layer: 101, alpha: 1)
        let sheet = RemoteDesktopWindows.Entry(id: 44, pid: 777, app: "Chrome", title: "Save",
                                               bounds: CGRect(x: 350, y: 200, width: 400, height: 260), layer: 0, alpha: 1)
        let siblingDoc = RemoteDesktopWindows.Entry(id: 45, pid: 777, app: "Chrome", title: "B",
                                                    bounds: CGRect(x: 120, y: 120, width: 1000, height: 700), layer: 0, alpha: 1)

        XCTAssertFalse(RemoteDesktopWindows.hasNonAttachmentSiblingAbove(id: 42, in: [menu, sheet, main]),
                       "附属菜单和保存面板在上面时不能再提主窗口把它们顶掉")
        XCTAssertTrue(RemoteDesktopWindows.hasNonAttachmentSiblingAbove(id: 42, in: [siblingDoc, main]),
                      "同 App 另一扇并列文档窗口在上面时需提回目标窗口")
    }
}
