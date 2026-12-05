import CoreGraphics
import XCTest
@testable import uTerm

/// 动作 → 输入序列（被控端展开），以及按序列真的经 `RemoteEventInjector` 合成出来的事件（`hidPost` 换成记录器，
/// 不动这台机器的鼠标）。
final class RemoteComputerUsePlannerTests: XCTestCase {
    private let size = CGSize(width: 1000, height: 500)

    private func inputs(_ action: RemoteComputerUseAction) throws -> [RemoteDesktopInput] {
        try RemoteComputerUsePlanner.plan(action, targetSize: size).get().compactMap {
            if case .input(let input) = $0 { return input }
            return nil
        }
    }

    private func pauses(_ action: RemoteComputerUseAction) throws -> [Int] {
        try RemoteComputerUsePlanner.plan(action, targetSize: size).get().compactMap {
            if case .pause(let millis) = $0 { return millis }
            return nil
        }
    }

    private func error(_ action: RemoteComputerUseAction) -> RemoteComputerUseError? {
        if case .failure(let error) = RemoteComputerUsePlanner.plan(action, targetSize: size) { return error }
        return nil
    }

    // MARK: 鼠标

    func test_click_moves_then_presses_and_releases() throws {
        XCTAssertEqual(try inputs(.click(x: 0.25, y: 0.5, button: .left, count: 1, modifiers: [])), [
            .move(x: 0.25, y: 0.5),
            .button(.left, down: true, clickCount: 1, x: 0.25, y: 0.5, modifiers: []),
            .button(.left, down: false, clickCount: 1, x: 0.25, y: 0.5, modifiers: []),
        ])
    }

    func test_double_and_triple_click_count_up_with_gaps() throws {
        let triple = try inputs(.click(x: 0.1, y: 0.1, button: .right, count: 3, modifiers: ["cmd"]))
        let downs = triple.compactMap { input -> UInt8? in
            if case .button(.right, true, let clicks, _, _, .command) = input { return clicks }
            return nil
        }
        XCTAssertEqual(downs, [1, 2, 3])
        XCTAssertEqual(try pauses(.click(x: 0.1, y: 0.1, button: .left, count: 2, modifiers: [])), [30])
        XCTAssertEqual(try inputs(.click(x: 0, y: 0, button: .left, count: 9, modifiers: [])).count, 7, "封顶三击")
    }

    func test_middle_button_maps_to_other() throws {
        XCTAssertEqual(try inputs(.mouseDown(x: 0.5, y: 0.5, button: .middle)).last,
                       .button(.other, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
    }

    func test_coordinates_are_clamped_and_non_finite_rejected() throws {
        XCTAssertEqual(try inputs(.move(x: -1, y: 2)), [.move(x: 0, y: 1)])
        XCTAssertEqual(error(.move(x: .nan, y: 0))?.code, "invalid_request")
        XCTAssertEqual(error(.click(x: 0, y: .infinity, button: .left, count: 1, modifiers: []))?.code, "invalid_request")
    }

    func test_drag_interpolates_every_eight_points_within_duration() throws {
        // 0 → 1 横向 1000 点：125 步。
        let action = RemoteComputerUseAction.drag(path: [.init(x: 0, y: 0.5), .init(x: 1, y: 0.5)], button: .left,
                                                  modifiers: [], durationMillis: 500)
        let list = try inputs(action)
        XCTAssertEqual(list.first, .move(x: 0, y: 0.5))
        XCTAssertEqual(list[1], .button(.left, down: true, clickCount: 1, x: 0, y: 0.5, modifiers: []))
        XCTAssertEqual(list.last, .button(.left, down: false, clickCount: 1, x: 1, y: 0.5, modifiers: []))
        let moves = list.dropFirst(2).dropLast()
        XCTAssertEqual(moves.count, 125)
        XCTAssertEqual(moves.last, .move(x: 1, y: 0.5))
        XCTAssertLessThanOrEqual(try pauses(action).reduce(0, +), 500)
        XCTAssertEqual(error(.drag(path: [.init(x: 0, y: 0)], button: .left, modifiers: [], durationMillis: 0))?.code,
                       "invalid_request")
    }

    func test_scroll_down_is_negative_wheel_and_split_into_notches() throws {
        let list = try inputs(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 3, unit: .lines, modifiers: []))
        XCTAssertEqual(list.first, .move(x: 0.5, y: 0.5))
        let wheels = list.compactMap { input -> (Float, Float)? in
            if case .scroll(let dx, let dy, .none) = input { return (dx, dy) }
            return nil
        }
        XCTAssertEqual(wheels.count, 3)
        XCTAssertTrue(wheels.allSatisfy { $0.0 == 0 && $0.1 == -40 }, "往下翻 = 滚轮为负，每格 40 点")

        let pixels = try inputs(.scroll(x: 0.5, y: 0.5, dx: -100, dy: 0, unit: .pixels, modifiers: ["shift"]))
        XCTAssertEqual(pixels[1], .key(code: 0x38, down: true, modifiers: .shift), "修饰键先按下")
        XCTAssertEqual(pixels.last, .key(code: 0x38, down: false, modifiers: []), "做完再松开")
        let horizontal = pixels.compactMap { input -> Float? in
            if case .scroll(let dx, _, _) = input { return dx }
            return nil
        }
        XCTAssertEqual(horizontal.reduce(0, +), 100, accuracy: 0.01)
        XCTAssertEqual(error(.scroll(x: 0, y: 0, dx: 0, dy: 0, unit: .lines, modifiers: []))?.code, "invalid_request")
    }

    // MARK: 键盘

    func test_combo_presses_modifiers_in_order_and_releases_in_reverse() throws {
        XCTAssertEqual(try inputs(.key(combo: "cmd+shift+t", repeatCount: 1)), [
            .key(code: 0x37, down: true, modifiers: .command),
            .key(code: 0x38, down: true, modifiers: [.command, .shift]),
            .key(code: 0x11, down: true, modifiers: [.command, .shift]),
            .key(code: 0x11, down: false, modifiers: [.command, .shift]),
            .key(code: 0x38, down: false, modifiers: .command),
            .key(code: 0x37, down: false, modifiers: []),
        ])
    }

    func test_key_names_and_aliases() throws {
        XCTAssertEqual(RemoteComputerUsePlanner.parseCombo("Return")?.key, RemoteKeyMap.Key.returnKey)
        XCTAssertEqual(RemoteComputerUsePlanner.parseCombo("ctrl+c")?.modifiers, .control)
        XCTAssertEqual(RemoteComputerUsePlanner.parseCombo("Page_Down")?.key, RemoteKeyMap.Key.pageDown)
        XCTAssertEqual(RemoteComputerUsePlanner.parseCombo("f12")?.key, RemoteKeyMap.Key.function[11])
        let plus = RemoteComputerUsePlanner.parseCombo("cmd++")
        XCTAssertEqual(plus?.modifiers, [.command, .shift], "+ 在 US 布局上要按 ⇧")
        XCTAssertEqual(RemoteComputerUsePlanner.parseCombo("?")?.modifiers, .shift)
        XCTAssertNil(RemoteComputerUsePlanner.parseCombo("cmd+nosuchkey"))
        XCTAssertNil(RemoteComputerUsePlanner.parseCombo("t+cmd"), "主键只能在最后")
        XCTAssertNil(RemoteComputerUsePlanner.parseCombo(""))
        let invalid = try XCTUnwrap(error(.key(combo: "hyper+x", repeatCount: 1)))
        XCTAssertEqual(invalid.code, "invalid_key")
        XCTAssertTrue(invalid.message.contains("hyper+x"))
        XCTAssertEqual(error(.click(x: 0, y: 0, button: .left, count: 1, modifiers: ["super-duper"]))?.code, "invalid_key")
    }

    func test_repeat_and_hold() throws {
        XCTAssertEqual(try inputs(.key(combo: "down", repeatCount: 3)).count, 6)
        XCTAssertEqual(try pauses(.key(combo: "down", repeatCount: 3)), [20, 20])
        XCTAssertEqual(try pauses(.holdKey(combo: "space", durationMillis: 600)), [600])
        XCTAssertEqual(try pauses(.holdKey(combo: "space", durationMillis: 999_999)), [10_000], "按住封顶 10 秒")
        let shiftOnly = try inputs(.holdKey(combo: "shift", durationMillis: 100))
        XCTAssertEqual(shiftOnly, [.key(code: 0x38, down: true, modifiers: .shift), .key(code: 0x38, down: false, modifiers: [])])
    }

    func test_type_chunks_text_and_turns_newlines_into_return() throws {
        let long = String(repeating: "字", count: 130)
        let list = try inputs(.type(text: long + "\nok"))
        XCTAssertEqual(list, [
            .text(String(repeating: "字", count: 64)),
            .text(String(repeating: "字", count: 64)),
            .text("字字"),
            .key(code: RemoteKeyMap.Key.returnKey, down: true, modifiers: []),
            .key(code: RemoteKeyMap.Key.returnKey, down: false, modifiers: []),
            .text("ok"),
        ])
        XCTAssertEqual(error(.type(text: ""))?.code, "invalid_request")
    }

    func test_non_input_actions_plan_nothing() throws {
        for action: RemoteComputerUseAction in [.screenshot(.init()), .cursor, .windows, .focusWindow(id: 1), .wait(millis: 5)] {
            XCTAssertEqual(try RemoteComputerUsePlanner.plan(action, targetSize: size).get(), [])
        }
    }

    // MARK: 中途停下

    func test_releases_lift_held_buttons_then_keys_then_modifiers() {
        let executed: [RemoteDesktopInput] = [
            .key(code: 0x37, down: true, modifiers: .command),
            .key(code: 0x11, down: true, modifiers: .command),
            .move(x: 0.3, y: 0.4),
            .button(.left, down: true, clickCount: 1, x: 0.3, y: 0.4, modifiers: []),
            .move(x: 0.6, y: 0.7),
        ]
        XCTAssertEqual(RemoteComputerUsePlanner.releases(after: executed), [
            .button(.left, down: false, clickCount: 1, x: 0.6, y: 0.7, modifiers: []),
            .key(code: 0x11, down: false, modifiers: []),
            .key(code: 0x37, down: false, modifiers: []),
        ])
        XCTAssertEqual(RemoteComputerUsePlanner.releases(after: try! inputs(.click(x: 0, y: 0, button: .left, count: 1,
                                                                                  modifiers: []))), [],
                       "做完了的点击没有要松开的")
    }

    // MARK: 经真的注入器合成事件

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(type: CGEventType, number: Int64, clicks: Int64, flags: CGEventFlags)] = []
        func add(_ event: CGEvent) {
            lock.lock()
            items.append((event.type, event.getIntegerValueField(.mouseEventNumber),
                          event.getIntegerValueField(.mouseEventClickState), event.flags))
            lock.unlock()
        }
        var all: [(type: CGEventType, number: Int64, clicks: Int64, flags: CGEventFlags)] {
            lock.lock(); defer { lock.unlock() }; return items
        }
    }

    private func makeExecutor(_ log: EventLog, humanInput: RemoteHumanInputClock = RemoteHumanInputClock(),
                              secure: @escaping @Sendable () -> Bool = { false },
                              sleep: @escaping @Sendable (Int) -> Void = { _ in }) -> RemoteComputerUseExecutor {
        let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 500),
                                           pixelWidth: 2000, pixelHeight: 1000)
        let injector = RemoteEventInjector(display: display, mouseEventNumberBase: RemoteComputerUseSession.mouseEventNumberBase,
                                           hidPost: { log.add($0) })
        return RemoteComputerUseExecutor(injector: injector, gate: NSLock(), humanInput: humanInput,
                                         secureInput: secure, sleep: sleep)
    }

    func test_double_click_through_real_injector_groups_by_event_number_in_agent_range() async throws {
        let log = EventLog()
        let executor = makeExecutor(log)
        let steps = try RemoteComputerUsePlanner.plan(.click(x: 0.5, y: 0.5, button: .left, count: 2, modifiers: []),
                                                      targetSize: size).get()
        let outcome = await executor.run(steps)
        XCTAssertNil(outcome.interrupted)
        let buttons = log.all.filter { [.leftMouseDown, .leftMouseUp].contains($0.type) }
        XCTAssertEqual(buttons.map(\.type), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        XCTAssertEqual(buttons.map(\.clicks), [1, 1, 2, 2], "第二下的 clickState 是 2，系统才认成双击")
        XCTAssertEqual(buttons[0].number, buttons[1].number, "按下与抬起同号（macOS 27 成组）")
        XCTAssertEqual(buttons[2].number, buttons[3].number)
        XCTAssertNotEqual(buttons[0].number, buttons[2].number)
        XCTAssertEqual(buttons.map(\.number), [RemoteComputerUseSession.mouseEventNumberBase + 1,
                                                RemoteComputerUseSession.mouseEventNumberBase + 1,
                                                RemoteComputerUseSession.mouseEventNumberBase + 2,
                                                RemoteComputerUseSession.mouseEventNumberBase + 2],
                       "程序的编号段和人的远程桌面分开，且写进事件后读回来不被截断（这个字段只存 16 位）")
    }

    func test_human_input_mid_drag_stops_and_releases_the_button() async throws {
        let log = EventLog()
        let human = RemoteHumanInputClock()
        let pausesSeen = Counter()
        let executor = makeExecutor(log, humanInput: human, sleep: { _ in
            // 拖到第三个停顿时人在远程桌面上动了。
            if pausesSeen.increment() == 3 { human.touch() }
        })
        let steps = try RemoteComputerUsePlanner.plan(
            .drag(path: [.init(x: 0, y: 0.5), .init(x: 1, y: 0.5)], button: .left, modifiers: [], durationMillis: 300),
            targetSize: size).get()
        let outcome = await executor.run(steps)
        XCTAssertEqual(outcome.interrupted?.code, "user_active")
        XCTAssertNotNil(outcome.interrupted?.completedSteps)
        XCTAssertLessThan(outcome.completed, steps.count)
        let types = log.all.map(\.type)
        XCTAssertEqual(types.filter { $0 == .leftMouseDown }.count, 1)
        XCTAssertEqual(types.last, .leftMouseUp, "停下时把按着的键松开，不留下拖了一半的状态")
        let down = try XCTUnwrap(log.all.first { $0.type == .leftMouseDown })
        XCTAssertEqual(log.all.last?.number, down.number, "补发的抬起和那次按下同号")
    }

    func test_secure_input_blocks_typing_but_not_clicking() async throws {
        let log = EventLog()
        let executor = makeExecutor(log, secure: { true })
        let typed = await executor.run(try RemoteComputerUsePlanner.plan(.type(text: "secret"), targetSize: size).get())
        XCTAssertEqual(typed.interrupted?.code, "secure_input")
        XCTAssertTrue(log.all.isEmpty, "一个字都没打")
        let modifierOnly = await executor.run(try RemoteComputerUsePlanner.plan(.key(combo: "cmd+v", repeatCount: 1),
                                                                                targetSize: size).get())
        XCTAssertEqual(modifierOnly.interrupted?.code, "secure_input")
        XCTAssertEqual(log.all.map(\.type), [.flagsChanged, .flagsChanged], "⌘ 按下后停住，补发了抬起")
        let clicked = await executor.run(try RemoteComputerUsePlanner.plan(
            .click(x: 0.5, y: 0.5, button: .left, count: 1, modifiers: []), targetSize: size).get())
        XCTAssertNil(clicked.interrupted)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }
}
