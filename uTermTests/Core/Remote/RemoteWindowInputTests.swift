import AppKit
import CoreGraphics
import XCTest
@testable import uTerm

/// 窗口模式的「独立键鼠」：输入直接投给窗口所在的进程，不走全局输入通道（`RemoteWindowInputTarget`）。
/// 这里只核规则和事件上带的字段；真的投给后台窗口收不收得到，是带着远控进程身份的探针量的（见类型注释）。
final class RemoteWindowInputTests: XCTestCase {
    private typealias Window = RemoteDesktopWindows.Entry

    /// 记下投出去的事件和写进去的窗口内坐标。
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var posted: [(event: CGEvent, pid: pid_t)] = []
        private var locations: [ObjectIdentifier: CGPoint] = [:]
        private var listed = 0
        private var lookedUp = 0
        private var measured = 0
        private var naps: [UInt64] = []
        var windows: [Window] = []
        /// 看的窗口不在屏幕上（别的桌面、最小化）：窗口表里没有它，只能单独查。
        var hiddenMain: Window?
        var clock: UInt64 = 1_000_000_000
        /// 目标 App 自己认为键盘该给哪扇窗口。
        var focused: UInt32?

        var hooks: RemoteWindowInputTarget.Hooks {
            RemoteWindowInputTarget.Hooks(
                windows: { [self] pid in
                    lock.withLock { listed += 1 }
                    return windows.filter { $0.pid == pid }
                },
                window: { [self] id in
                    lock.withLock { lookedUp += 1 }
                    return hiddenMain ?? windows.first { $0.id == id }
                },
                post: { [self] event, pid in lock.withLock { posted.append((event, pid)) } },
                setWindowLocation: { [self] event, point in lock.withLock { locations[ObjectIdentifier(event)] = point } },
                now: { [self] in clock },
                sleep: { [self] nanos in
                    lock.withLock { naps.append(nanos) }
                    clock += nanos
                },
                screens: { [self] in
                    lock.withLock { measured += 1 }
                    return [CGRect(x: 0, y: 0, width: 1512, height: 982)]
                },
                focusedWindow: { [self] _ in focused })
        }

        var slept: [UInt64] { lock.withLock { naps } }

        var events: [CGEvent] { lock.withLock { posted.map(\.event) } }
        var pids: Set<pid_t> { lock.withLock { Set(posted.map(\.pid)) } }
        var listCount: Int { lock.withLock { listed } }
        /// 一共跨进程问了系统几次（窗口表、单扇窗口、显示器）。
        var systemQueries: Int { lock.withLock { listed + lookedUp + measured } }
        func local(_ event: CGEvent) -> CGPoint? { lock.withLock { locations[ObjectIdentifier(event)] } }
        func clear() { lock.withLock { posted = [] } }
    }

    private final class PointLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [CGPoint] = []
        func add(_ point: CGPoint) { lock.withLock { stored.append(point) } }
        var points: [CGPoint] { lock.withLock { stored } }
    }

    private let pid: pid_t = 4242
    private let main: UInt32 = 42

    private func window(_ id: UInt32, _ bounds: CGRect, layer: Int = 0, pid: pid_t? = nil) -> Window {
        Window(id: id, pid: pid ?? self.pid, app: "App", title: "", bounds: bounds, layer: layer, alpha: 1)
    }

    private func makeTarget(front: Bool = false) -> (RemoteWindowInputTarget, Recorder) {
        let recorder = Recorder()
        recorder.windows = [window(main, CGRect(x: 100, y: 200, width: 800, height: 600))]
        let target = RemoteWindowInputTarget(windowID: main, pid: pid, isFront: front, source: nil, hooks: recorder.hooks)
        return (target, recorder)
    }

    private func mouse(_ type: CGEventType, at point: CGPoint) -> CGEvent {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)!
    }

    private func wheel(at point: CGPoint) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -24, wheel2: 0, wheel3: 0)!
        event.location = point
        return event
    }

    private func field(_ event: CGEvent, _ raw: UInt32) -> Int64 {
        event.getIntegerValueField(CGEventField(rawValue: raw)!)
    }

    /// AppKit 内部事件的子类型：1 = App 被激活，2 = 退到后台。不是这种事件返回 nil。
    private func activationSubtype(_ event: CGEvent) -> Int? {
        guard let converted = NSEvent(cgEvent: event), converted.type == .appKitDefined else { return nil }
        return Int(converted.subtype.rawValue)
    }

    // MARK: - 寻址

    func test_click_is_addressed_to_the_window_and_posted_to_its_process() {
        let (target, recorder) = makeTarget(front: true)
        let point = CGPoint(x: 350, y: 420)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp],
                       "目标本来就是前台 App：不用先发「激活」；按下之前先移过去")
        XCTAssertEqual(recorder.pids, [pid])
        for event in recorder.events {
            XCTAssertEqual(event.getIntegerValueField(.mouseEventWindowUnderMousePointer), 42)
            XCTAssertEqual(event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent), 42)
            XCTAssertEqual(event.getIntegerValueField(.eventTargetUnixProcessID), Int64(pid))
            XCTAssertEqual(field(event, 51), 42, "私有字段：窗口号")
            XCTAssertEqual(recorder.local(event), CGPoint(x: 250, y: 220), "窗口内坐标，左上角原点")
        }
        XCTAssertEqual(recorder.events[1].getDoubleValueField(.mouseEventPressure), 1)
        XCTAssertEqual(recorder.events[2].getDoubleValueField(.mouseEventPressure), 0)
    }

    func test_events_over_an_open_menu_go_to_the_menu_window() {
        let (target, recorder) = makeTarget(front: true)
        // 菜单是目标进程的另一个窗口，层级不是 0，排在看的窗口前面，可以伸到窗口外面。
        recorder.windows.insert(window(77, CGRect(x: 600, y: 700, width: 220, height: 240), layer: 101), at: 0)
        let onMenu = CGPoint(x: 650, y: 760)
        target.deliverMouse(mouse(.leftMouseDown, at: onMenu), at: onMenu, phase: .down)
        XCTAssertEqual(field(recorder.events[0], 51), 77)
        XCTAssertEqual(recorder.local(recorder.events[0]), CGPoint(x: 50, y: 60))
        // 同一次按键的拖动和抬起沿用按下时的那个窗口，哪怕指针已经离开它。
        let away = CGPoint(x: 300, y: 300)
        target.deliverMouse(mouse(.leftMouseDragged, at: away), at: away, phase: .drag)
        target.deliverMouse(mouse(.leftMouseUp, at: away), at: away, phase: .up)
        XCTAssertEqual(recorder.events.map { field($0, 51) }, [77, 77, 77, 77], "移过去、按下、拖动、抬起")
        // 下一次按在菜单外面：给看的窗口。
        target.deliverMouse(mouse(.leftMouseDown, at: away), at: away, phase: .down)
        XCTAssertEqual(field(recorder.events[4], 51), 42)
    }

    func test_resolve_only_accepts_attachments_in_front_of_the_window() {
        let target = window(42, CGRect(x: 100, y: 200, width: 800, height: 600))
        let point = CGPoint(x: 500, y: 500)
        // sheet：比看的窗口小、中心在它里面的普通窗口。
        let sheet = window(50, CGRect(x: 300, y: 250, width: 400, height: 300))
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [sheet, target])?.id, 50)
        // 同一个 App 的另一个文档窗口碰巧盖在上面：画面里没有它，点击落到看的窗口上。
        let sibling = window(51, CGRect(x: 0, y: 0, width: 1400, height: 900))
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [sibling, target])?.id, 42)
        let offset = window(52, CGRect(x: -300, y: 300, width: 700, height: 400))
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: CGPoint(x: 300, y: 500), main: 42, in: [offset, target])?.id, 42,
                       "中心在看的窗口外面：是另一个窗口，不是它的附属")
        // 同样大小、叠在同一个位置（两个浏览器窗口）：是另一个窗口。稍微错开一点的也是。
        let twin = window(54, target.bounds)
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [twin, target])?.id, 42)
        let cascaded = window(55, target.bounds.offsetBy(dx: 20, dy: 20))
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [cascaded, target])?.id, 42)
        // 排在看的窗口后面的不管。
        let menuBehind = window(53, CGRect(x: 400, y: 400, width: 300, height: 300), layer: 101)
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [target, menuBehind])?.id, 42)
        // 点不在附属窗口上：给看的窗口，哪怕点在它外面（菜单伸出去的那截之外）。
        XCTAssertEqual(RemoteWindowInputTarget.resolve(point: CGPoint(x: 10, y: 10), main: 42, in: [sheet, target])?.id, 42)
        XCTAssertNil(RemoteWindowInputTarget.resolve(point: point, main: 42, in: [sheet]), "看的窗口不在屏幕上")
    }

    func test_window_off_screen_still_receives_events_at_its_last_position() {
        // 窗口在别的桌面、或者最小化了：屏幕上的窗口表里没有它，照它自己的位置投。
        let recorder = Recorder()
        let hidden = window(main, CGRect(x: 100, y: 200, width: 800, height: 600))
        let target = RemoteWindowInputTarget(
            windowID: main, pid: pid, isFront: true, source: nil,
            hooks: RemoteWindowInputTarget.Hooks(windows: { _ in [] }, window: { _ in hidden },
                                                 post: recorder.hooks.post, setWindowLocation: recorder.hooks.setWindowLocation,
                                                 now: { 0 }, sleep: { _ in }))
        let point = CGPoint(x: 150, y: 260)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved, .leftMouseDown])
        XCTAssertEqual(recorder.local(recorder.events[1]), CGPoint(x: 50, y: 60))
    }

    func test_window_list_is_reused_for_moves_and_refreshed_on_press() {
        let (target, recorder) = makeTarget(front: true)
        let point = CGPoint(x: 300, y: 300)
        for _ in 0..<5 { target.deliverMouse(mouse(.mouseMoved, at: point), at: point, phase: .hover) }
        XCTAssertEqual(recorder.listCount, 1, "没按着键的移动沿用查到的窗口表")
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        XCTAssertEqual(recorder.listCount, 2, "按下时重新查：菜单可能刚弹出来")
        recorder.clock += RemoteWindowInputTarget.windowListLifetimeNanos + 1
        target.deliverScroll(wheel(at: point), at: point)
        XCTAssertEqual(recorder.listCount, 3, "过期了重新查")
    }

    /// 看的窗口不在屏幕上时，从前每个移动、拖动、滚动事件都要单独查它一次（系统忙时一次几毫秒），还逐事件问显示器。
    func test_events_on_an_off_screen_window_do_not_query_the_system_per_event() {
        let recorder = Recorder()
        recorder.hiddenMain = window(main, CGRect(x: 100, y: 200, width: 800, height: 600))
        let target = RemoteWindowInputTarget(windowID: main, pid: pid, isFront: true, source: nil, hooks: recorder.hooks)
        let point = CGPoint(x: 150, y: 260)
        let normalized = CGPoint(x: 0.25, y: 0.5)
        let before = recorder.systemQueries
        for _ in 0..<100 {
            target.deliverMouse(mouse(.mouseMoved, at: point), at: point, normalized: normalized, phase: .hover)
        }
        XCTAssertLessThanOrEqual(recorder.systemQueries - before, 3, "窗口表、那扇窗口、显示器各查一次")

        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, normalized: normalized, phase: .down)
        let pressed = recorder.systemQueries
        for _ in 0..<100 {
            target.deliverMouse(mouse(.leftMouseDragged, at: point), at: point, normalized: normalized, phase: .drag)
        }
        XCTAssertEqual(recorder.systemQueries, pressed, "按住拖动途中一次都不查")
    }

    // MARK: - 激活

    func test_first_press_in_a_background_app_activates_it_and_swallows_the_first_mouse() throws {
        let (target, recorder) = makeTarget(front: false)
        let point = CGPoint(x: 350, y: 420)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        let events = recorder.events
        XCTAssertEqual(events.count, 5, "激活 + 窗口外垫的按下、抬起 + 移过去 + 真正的按下")
        XCTAssertEqual(activationSubtype(events[0]), 1, "先告诉目标「你被激活了」")
        XCTAssertEqual(field(events[0], 51), 42)
        // 垫的那一下点在窗口外面：不接受「激活窗口的那一下点击」的视图会把激活后的第一下丢掉，让它丢这一下。
        XCTAssertEqual(events[1].type, .leftMouseDown)
        XCTAssertEqual(events[2].type, .leftMouseUp)
        XCTAssertEqual(recorder.local(events[1]), CGPoint(x: -1, y: -1))
        XCTAssertEqual(recorder.local(events[2]), CGPoint(x: -1, y: -1))
        XCTAssertEqual(events[1].getIntegerValueField(.mouseEventNumber), events[2].getIntegerValueField(.mouseEventNumber))
        XCTAssertEqual(events[1].getIntegerValueField(.mouseEventNumber), RemoteMouseEventNumber.windowPrimer.number(1),
                       "垫的那一下用自己的编号段，写进事件后不被截成和人的点击撞号的 1、2、3…")
        XCTAssertEqual(events[3].type, .mouseMoved)
        XCTAssertEqual(events[4].type, .leftMouseDown)
        XCTAssertEqual(recorder.local(events[4]), CGPoint(x: 250, y: 220))
        XCTAssertEqual(recorder.pids, [pid])

        // 之后不再发：重复的「激活」目标每次都会当真。
        recorder.clear()
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.deliverKey(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        XCTAssertEqual(recorder.events.count, 3)
        XCTAssertTrue(recorder.events.allSatisfy { activationSubtype($0) == nil })
    }

    // MARK: - 像真鼠标

    func test_every_event_carries_the_current_time() throws {
        // 按时间戳算按了多久、双击间隔的实现要它是对的。私有字段 58 就是时间戳，读出来应该是同一个数。
        let (target, recorder) = makeTarget(front: false)
        let point = CGPoint(x: 350, y: 420)
        recorder.clock = 5_000_000_000
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        recorder.clock = 5_200_000_000
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        target.deliverScroll(wheel(at: point), at: point)
        target.deliverKey(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        target.finish()
        let stamps = recorder.events.map(\.timestamp)
        XCTAssertEqual(stamps.prefix(5), [5_000_000_000, 5_000_000_000, 5_000_000_000, 5_000_000_000, 5_000_000_000],
                       "激活、垫的两下、移过去、按下")
        XCTAssertEqual(Array(stamps.dropFirst(5)), [5_200_000_000, 5_200_000_000, 5_200_000_000, 5_200_000_000],
                       "抬起、滚轮、按键、撤掉激活")
        XCTAssertEqual(field(recorder.events[4], 58), 5_000_000_000)
        XCTAssertTrue(recorder.slept.isEmpty, "按了 200 ms：不用再等")
    }

    func test_press_is_preceded_by_a_move_unless_the_pointer_is_already_there() {
        // 真鼠标总是先到再按。触摸屏模式下一点就是按下，目标没见过指针到那儿。
        let (target, recorder) = makeTarget(front: true)
        let first = CGPoint(x: 350, y: 420), second = CGPoint(x: 600, y: 500)
        target.deliverMouse(mouse(.mouseMoved, at: first), at: first, phase: .hover)
        target.deliverMouse(mouse(.leftMouseDown, at: first), at: first, phase: .down)
        target.deliverMouse(mouse(.leftMouseUp, at: first), at: first, phase: .up)
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp], "指针已经在那儿：不重复移")
        recorder.clear()
        target.deliverMouse(mouse(.leftMouseDown, at: second), at: second, phase: .down)
        XCTAssertEqual(recorder.events.map(\.type), [.mouseMoved, .leftMouseDown])
        XCTAssertEqual(recorder.events[0].location, second)
        XCTAssertEqual(recorder.local(recorder.events[0]), CGPoint(x: 500, y: 300))
        XCTAssertEqual(field(recorder.events[0], 51), 42)
    }

    func test_a_quick_tap_is_held_for_a_minimum_time() {
        // 手机上的一下轻点是按下、抬起紧挨着发的：按帧轮询状态的实现会漏掉，至少按住一小会儿。
        let (target, recorder) = makeTarget(front: true)
        let point = CGPoint(x: 350, y: 420)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        recorder.clock += 4_000_000
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        XCTAssertEqual(recorder.slept, [RemoteWindowInputTarget.minimumPressNanos - 4_000_000])
        let events = recorder.events
        XCTAssertEqual(events.last?.type, .leftMouseUp)
        XCTAssertEqual(events.last.map { $0.timestamp - events[events.count - 2].timestamp },
                       RemoteWindowInputTarget.minimumPressNanos, "抬起的时间戳也是等完之后的")
        // 拖了一会儿才抬起：不等。
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        recorder.clock += 80_000_000
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        XCTAssertEqual(recorder.slept.count, 1)
    }

    func test_typing_activates_first_and_keys_are_not_window_addressed() throws {
        let (target, recorder) = makeTarget(front: false)
        target.deliverKey(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        let events = recorder.events
        XCTAssertEqual(events.count, 4, "系统文本框和中文输入要目标自以为是当前 App")
        XCTAssertEqual(activationSubtype(events[0]), 1)
        XCTAssertEqual(events[3].type, .keyDown)
        XCTAssertNil(recorder.local(events[3]), "键盘事件直接到第一响应者，不带窗口内坐标")
    }

    func test_moves_and_scrolling_do_not_activate() {
        let (target, recorder) = makeTarget(front: false)
        let point = CGPoint(x: 300, y: 300)
        target.deliverMouse(mouse(.mouseMoved, at: point), at: point, phase: .hover)
        target.deliverScroll(wheel(at: point), at: point)
        XCTAssertEqual(recorder.events.count, 2, "只是看看、滚一滚：不去动目标的激活状态")
        XCTAssertTrue(recorder.events.allSatisfy { activationSubtype($0) == nil && field($0, 51) == 42 })
    }

    func test_activation_is_redone_after_the_app_really_was_front_and_lost_it() {
        let (target, recorder) = makeTarget(front: false)
        let point = CGPoint(x: 350, y: 420)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        // 别的 App 之间来回切：和目标无关，不重发。
        target.frontApplicationChanged(to: 1)
        target.frontApplicationChanged(to: 2)
        recorder.clear()
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        XCTAssertEqual(recorder.events.count, 2)
        // 坐在 Mac 前的人点了目标：它真的是前台 App，不用发。
        target.frontApplicationChanged(to: pid)
        recorder.clear()
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.deliverMouse(mouse(.leftMouseUp, at: point), at: point, phase: .up)
        XCTAssertEqual(recorder.events.count, 2)
        // 又切到了别的 App：系统让目标退到了后台，我们之前发的不算数了，再发一次。
        target.frontApplicationChanged(to: 1)
        recorder.clear()
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        XCTAssertEqual(recorder.events.count, 4)
        XCTAssertEqual(activationSubtype(recorder.events[0]), 1)
    }

    func test_finish_tells_the_app_it_is_no_longer_active_only_if_we_activated_it() {
        let point = CGPoint(x: 350, y: 420)
        // 没发过「激活」：什么都不用撤。
        var (target, recorder) = makeTarget(front: false)
        target.deliverMouse(mouse(.mouseMoved, at: point), at: point, phase: .hover)
        recorder.clear()
        target.finish()
        XCTAssertTrue(recorder.events.isEmpty)
        // 发过：告诉它退到后台了，窗口画回没激活的样子。
        (target, recorder) = makeTarget(front: false)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        recorder.clear()
        target.finish()
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(activationSubtype(recorder.events[0]), 2)
        recorder.clear()
        target.finish()
        XCTAssertTrue(recorder.events.isEmpty, "只撤一次")
        // 发过之后目标真的成了前台 App：它确实是激活的，不能告诉它退到后台了。
        (target, recorder) = makeTarget(front: false)
        target.deliverMouse(mouse(.leftMouseDown, at: point), at: point, phase: .down)
        target.frontApplicationChanged(to: pid)
        recorder.clear()
        target.finish()
        XCTAssertTrue(recorder.events.isEmpty)
    }

    // MARK: - 注入器接上投递目标

    private let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 100, y: 200, width: 800, height: 600),
                                               pixelWidth: 1600, pixelHeight: 1200, windowID: 42)

    func test_injector_routes_everything_to_the_window_and_keeps_its_own_pointer() {
        let (target, recorder) = makeTarget(front: true)
        let leaked = Recorder()
        let injector = RemoteEventInjector(display: display, windowTarget: target,
                                           hidPost: { leaked.hooks.post($0, 0) })
        XCTAssertEqual(injector.virtualPointer, CGPoint(x: 500, y: 500), "起点在窗口正中")
        injector.inject(.move(x: 0.25, y: 0.5))
        XCTAssertEqual(injector.virtualPointer, CGPoint(x: 300, y: 500), "Mac 上的指针不动，主控端的指针跟着这里走")
        injector.inject(.button(.left, down: true, clickCount: 1, x: 0.25, y: 0.5, modifiers: []))
        injector.inject(.move(x: 0.5, y: 0.5))
        injector.inject(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        injector.inject(.scroll(dx: 0, dy: -24, phase: .changed))
        injector.inject(.key(code: 0, down: true, modifiers: []))
        injector.inject(.text("你好"))
        let types = recorder.events.map(\.type)
        XCTAssertEqual(types, [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel,
                               .keyDown, .keyDown, .keyUp])
        XCTAssertEqual(recorder.local(recorder.events[1]), CGPoint(x: 200, y: 300))
        XCTAssertEqual(recorder.local(recorder.events[2]), CGPoint(x: 400, y: 300))
        XCTAssertEqual(recorder.events[2].getDoubleValueField(.mouseEventPressure), 1, "拖动中")
        XCTAssertTrue(leaked.events.isEmpty, "没有一个事件走全局输入通道")
    }

    func test_stopping_releases_held_buttons_through_the_window_and_undoes_the_activation() {
        let (target, recorder) = makeTarget(front: false)
        let injector = RemoteEventInjector(display: display, windowTarget: target, hidPost: { _ in XCTFail("走了全局通道") })
        injector.inject(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        recorder.clear()
        injector.releaseButtons()
        XCTAssertEqual(recorder.events.count, 2)
        XCTAssertEqual(recorder.events[0].type, .leftMouseUp)
        XCTAssertEqual(activationSubtype(recorder.events[1]), 2)
    }

    func test_global_channel_checks_what_covers_the_point_before_each_press() {
        // 主控端关了独立键鼠（或建不了投递目标）：走全局通道，按下之前先看这个点上是不是盖着别的 App 的窗口。
        let guarded = PointLog()
        let posted = Recorder()
        let injector = RemoteEventInjector(display: display, pressGuard: { guarded.add($0) },
                                           hidPost: { posted.hooks.post($0, 0) })
        XCTAssertNil(injector.virtualPointer, "走全局通道：主控端的指针跟着 Mac 的真实指针")
        injector.inject(.move(x: 0.5, y: 0.5))
        XCTAssertEqual(guarded.points, [])
        injector.inject(.button(.left, down: true, clickCount: 1, x: 0.25, y: 0.5, modifiers: []))
        XCTAssertEqual(guarded.points, [CGPoint(x: 300, y: 500)], "按下之前查一次，查的是按下的位置")
        injector.inject(.button(.left, down: false, clickCount: 1, x: 0.25, y: 0.5, modifiers: []))
        XCTAssertEqual(guarded.points.count, 1, "抬起不查")
        injector.inject(.scroll(dx: 0, dy: 0, phase: .began))
        injector.inject(.scroll(dx: 0, dy: -20, phase: .changed))
        XCTAssertEqual(guarded.points.count, 2, "应用窗口走全局通道时，双指滚动起手同样检查遮挡并提窗，滚动途中不重复查")
        XCTAssertEqual(posted.events.map(\.type), [.mouseMoved, .leftMouseDown, .leftMouseUp, .scrollWheel, .scrollWheel])
    }

    func test_window_scroll_gesture_refreshes_once_on_began_and_locks_target_across_120hz_momentum() {
        let (target, recorder) = makeTarget(front: true)
        let point = CGPoint(x: 300, y: 300)
        // 先热一次缓存，随后在 250ms 缓存期内弹出了菜单，紧接着双指起手滚动：
        target.deliverMouse(mouse(.mouseMoved, at: point), at: point, phase: .hover)
        XCTAssertEqual(recorder.listCount, 1)

        // 起手 `.began` 必须现查一次（抓刚弹出的菜单/浮层），之后整个滚动与 120Hz 惯性跨过多次 250ms 也不再阻塞查询系统窗口表。
        target.deliverScroll(wheel(at: point), at: point, phase: .began)
        XCTAssertEqual(recorder.listCount, 2)
        for phase in [RemoteScrollPhase.changed, .changed, .ended, .momentumBegan, .momentum, .momentum, .momentumEnded] {
            recorder.clock += RemoteWindowInputTarget.windowListLifetimeNanos + 10_000_000
            target.deliverScroll(wheel(at: point), at: point, phase: phase)
        }
        XCTAssertEqual(recorder.listCount, 2, "整段滚动 + 120Hz 惯性期间零额外 CGWindowList 查询")
        XCTAssertEqual(recorder.events.filter { $0.type == .scrollWheel }.count, 8)
    }

    // MARK: - 窗口表上的规则

    func test_obstruction_is_another_apps_ordinary_window_on_top_at_that_point() {
        let target = window(42, CGRect(x: 100, y: 200, width: 800, height: 600))
        let point = CGPoint(x: 500, y: 500)
        let other = window(60, CGRect(x: 400, y: 400, width: 500, height: 500), pid: 9)
        XCTAssertEqual(RemoteDesktopWindows.obstruction(to: pid, at: point, in: [other, target])?.id, 60)
        XCTAssertNil(RemoteDesktopWindows.obstruction(to: pid, at: point, in: [target, other]), "它在下面")
        XCTAssertNil(RemoteDesktopWindows.obstruction(to: pid, at: CGPoint(x: 150, y: 250), in: [other, target]), "没盖到这个点")
        // 别的进程不是普通层级的窗口（铺满屏幕的透明浮层、程序坞）：提窗口也盖不过，不算。
        let overlay = window(61, CGRect(x: 0, y: 0, width: 2000, height: 1200), layer: 25, pid: 9)
        XCTAssertNil(RemoteDesktopWindows.obstruction(to: pid, at: point, in: [overlay, target]))
        XCTAssertEqual(RemoteDesktopWindows.obstruction(to: pid, at: point, in: [overlay, other, target])?.id, 60)
        // 自己的菜单在最上面：不算被盖住。
        let menu = window(62, CGRect(x: 450, y: 450, width: 200, height: 200), layer: 101)
        XCTAssertNil(RemoteDesktopWindows.obstruction(to: pid, at: point, in: [menu, other, target]))
    }

    func test_own_attached_panel_above_does_not_count_as_a_sibling() {
        let mainWindow = window(main, CGRect(x: 0, y: 30, width: 1426, height: 1003))
        let panel = window(86, CGRect(x: 500, y: 700, width: 400, height: 120))
        XCTAssertFalse(RemoteDesktopWindows.hasSiblingAbove(id: main, in: [panel, mainWindow]), "自己的小面板：开流时不用提窗口")
    }

    func test_sibling_above_means_another_ordinary_window_of_the_same_app_overlaps_it() {
        let target = window(42, CGRect(x: 100, y: 200, width: 800, height: 600))
        let sibling = window(43, CGRect(x: 300, y: 300, width: 800, height: 600))
        let other = window(60, CGRect(x: 0, y: 0, width: 2000, height: 1200), pid: 9)
        XCTAssertTrue(RemoteDesktopWindows.hasSiblingAbove(id: 42, in: [sibling, target]))
        XCTAssertFalse(RemoteDesktopWindows.hasSiblingAbove(id: 42, in: [target, sibling]))
        XCTAssertFalse(RemoteDesktopWindows.hasSiblingAbove(id: 42, in: [other, target]), "别的 App 盖着不用提：流照出、点击照到")
        let apart = window(44, CGRect(x: 1000, y: 900, width: 300, height: 200))
        XCTAssertFalse(RemoteDesktopWindows.hasSiblingAbove(id: 42, in: [apart, target]), "不重叠")
        XCTAssertFalse(RemoteDesktopWindows.hasSiblingAbove(id: 42, in: [sibling]), "窗口不在屏幕上")
    }

    func test_global_channel_window_injector_switches_to_postToPid_while_locked_and_restores_on_unlock() {
        let (target, pidLog) = makeTarget(front: false)
        let display = RemoteDesktopDisplay(id: 1, bounds: CGRect(x: 100, y: 200, width: 800, height: 600),
                                           pixelWidth: 1600, pixelHeight: 1200, windowID: main)
        final class BoolBox: @unchecked Sendable { var value = false }
        let locked = BoolBox()
        let guarded = PointLog()
        let hidLog = Recorder()
        let injector = RemoteEventInjector(
            display: display,
            windowTarget: target,
            alwaysUsesWindowTarget: false,
            isScreenLocked: { locked.value },
            pressGuard: { guarded.add($0) },
            hidPost: { hidLog.hooks.post($0, 0) }
        )

        // 解锁态：走全局 HID + pressGuard，不走按进程投递。
        injector.inject(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        injector.inject(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        XCTAssertEqual(guarded.points.count, 1, "解锁态点击前走提窗保护")
        XCTAssertEqual(hidLog.events.count, 2, "解锁态事件走全局 HID")
        XCTAssertTrue(pidLog.events.isEmpty, "解锁态不走 postToPid")

        // 锁屏态：自动切到 postToPid，跳过 pressGuard，不掉进 loginwindow，并暴露虚拟指针。
        locked.value = true
        injector.inject(.button(.left, down: true, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        XCTAssertNotNil(injector.virtualPointer, "锁屏借用 postToPid 期间应暴露虚拟指针")
        // 按住途中突然解锁：抬起必须锁定在同一通道（postToPid），防止通道撕裂卡键！
        locked.value = false
        let hidCountDuringHold = hidLog.events.count
        injector.inject(.button(.left, down: false, clickCount: 1, x: 0.5, y: 0.5, modifiers: []))
        XCTAssertEqual(hidLog.events.count, hidCountDuringHold, "按住途中解锁时抬起必须留在 postToPid，不能发往全局 HID")

        locked.value = true
        injector.inject(.text("hi"))
        XCTAssertEqual(guarded.points.count, 1, "锁屏态跳过 pressGuard")
        XCTAssertEqual(hidLog.events.count, 2, "锁屏态不再发往全局 HID")
        XCTAssertFalse(pidLog.events.isEmpty, "锁屏态事件直达目标进程")
        XCTAssertTrue(pidLog.events.contains { $0.type == .leftMouseDown })
        XCTAssertTrue(pidLog.events.contains { $0.type == .leftMouseUp })
        XCTAssertTrue(pidLog.events.contains { $0.type == .keyDown })

        // 重新解锁且空闲：自动切回全局 HID，并向目标进程发一次反激活通知（appKitDefined）。
        locked.value = false
        let beforeUnlockPidCount = pidLog.events.count
        injector.inject(.move(x: 0.25, y: 0.25))
        XCTAssertNil(injector.virtualPointer, "切回全局 HID 后不再使用虚拟指针")
        XCTAssertEqual(hidLog.events.count, 3, "解锁后恢复走全局 HID")
        XCTAssertEqual(pidLog.events.count, beforeUnlockPidCount + 1, "切回全局通道时撤掉假激活态")
    }

    /// 回归：目标 App 已在前台（`isFront == true`），但同进程的另一扇文档窗口（99）叠在目标窗口（42）前面时，
    /// 首次向 42 发快捷键（如 ⌘A）应先在 42 的 `(-1, -1)` 垫一次无害点击把该进程内的 `keyWindow` 切到 42，
    /// 且不发重复的 `appKitDefined` 激活事件，后续连续按键不再重复垫点击；若上面只是菜单或附属 sheet 则不垫。
    func test_key_delivery_primes_target_window_when_sibling_document_window_is_above() throws {
        let (target, recorder) = makeTarget(front: true)
        let mainBounds = CGRect(x: 100, y: 200, width: 800, height: 600)
        // 1. 仅附属菜单与 sheet 在前面时：直接发 keyDown，零额外事件。
        let menu = window(70, CGRect(x: 140, y: 240, width: 200, height: 220), layer: 101)
        let sheet = window(71, CGRect(x: 300, y: 300, width: 360, height: 240))
        recorder.windows = [menu, sheet, window(main, mainBounds)]

        let cmdADown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        cmdADown.flags = .maskCommand
        target.deliverKey(cmdADown)
        XCTAssertEqual(recorder.events.map(\.type), [.keyDown])

        // 2. 同进程另一扇全尺寸文档窗口（99）排在目标窗口（42）前面：首次 keyDown 前垫一次 (-1, -1) 点击切回 keyWindow，不发激活通知。
        recorder.clear()
        recorder.clock += RemoteWindowInputTarget.windowListLifetimeNanos + 1
        let siblingDoc = window(99, CGRect(x: 120, y: 220, width: 800, height: 600))
        recorder.windows = [siblingDoc, window(main, mainBounds)]

        target.deliverKey(cmdADown)
        XCTAssertEqual(recorder.events.map(\.type), [.leftMouseDown, .leftMouseUp, .keyDown])
        XCTAssertTrue(recorder.events.allSatisfy { activationSubtype($0) == nil }, "App 已在前台：不发重复的激活事件")
        XCTAssertEqual(field(recorder.events[0], 51), 42)
        XCTAssertEqual(recorder.local(recorder.events[0]), CGPoint(x: -1, y: -1))
        XCTAssertEqual(recorder.events[2].flags.intersection(.maskCommand), .maskCommand)

        // 3. 紧接着再发按键：同一前台世代内已切过 keyWindow，不再重复垫点击。
        recorder.clear()
        let cmdAUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false))
        cmdAUp.flags = .maskCommand
        target.deliverKey(cmdAUp)
        target.deliverKey(cmdADown)
        XCTAssertEqual(recorder.events.map(\.type), [.keyUp, .keyDown])
    }

    func test_typing_after_a_pause_takes_the_keyboard_back_from_another_window_of_the_same_app() throws {
        let (target, recorder) = makeTarget(front: true)
        let mainWindow = window(main, CGRect(x: 100, y: 200, width: 800, height: 600))
        let sheet = window(71, CGRect(x: 300, y: 300, width: 360, height: 240))
        recorder.windows = [window(99, CGRect(x: 120, y: 220, width: 800, height: 600)), sheet, mainWindow]
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        target.deliverKey(key)
        XCTAssertEqual(recorder.events.map(\.type), [.leftMouseDown, .leftMouseUp, .keyDown])

        // Mac 前的人点了同一个 App 的另一扇窗口：前台 App、窗口上下都没变。隔一会儿再打字，要先把键盘拿回来。
        recorder.focused = 99
        recorder.clear()
        recorder.clock += RemoteWindowInputTarget.keyFocusRecheckNanos
        target.deliverKey(key)
        XCTAssertEqual(recorder.events.map(\.type), [.leftMouseDown, .leftMouseUp, .keyDown])
        // 连着打的不问。
        recorder.clear()
        target.deliverKey(key)
        XCTAssertEqual(recorder.events.map(\.type), [.keyDown])
        // 键盘在它自己的 sheet 上：不能垫点击。
        recorder.focused = 71
        recorder.clear()
        recorder.clock += RemoteWindowInputTarget.keyFocusRecheckNanos
        target.deliverKey(key)
        XCTAssertEqual(recorder.events.map(\.type), [.keyDown])
    }

    func test_typing_into_a_window_on_another_desktop_takes_the_keyboard_from_the_visible_one() throws {
        let (target, recorder) = makeTarget(front: true)
        recorder.hiddenMain = window(main, CGRect(x: 100, y: 200, width: 800, height: 600))
        recorder.windows = [window(99, CGRect(x: 0, y: 30, width: 700, height: 500))]
        target.deliverKey(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)))
        XCTAssertEqual(recorder.events.map(\.type), [.leftMouseDown, .leftMouseUp, .keyDown])
        XCTAssertEqual(field(recorder.events[0], 51), 42, "垫在看的窗口上")
    }

    func test_remote_focused_hover_primes_once_rebases_parked_bounds_and_deactivates_on_blur() {
        let (target, recorder) = makeTarget(front: false)
        // 窗口已停泊到物理屏左侧外角（x = -799, y = 1276），注入器若仍持旧坐标则靠归一化坐标实时重算到真实未裁切位置。
        let parkedBounds = CGRect(x: -799, y: 1276, width: 800, height: 600)
        recorder.windows = [window(main, parkedBounds)]
        target.invalidateWindowCache()

        // 1. 远端代理窗口获焦后：首次 hover 即触发一次激活与 (-1, -1) 垫击，使 AppKit/WebKit/Electron 立即派发 mouseMoved。
        target.setRemoteFocused(true)
        let stalePoint = CGPoint(x: 200, y: 300) // 对应停泊前旧坐标
        let actual = target.deliverMouse(
            mouse(.mouseMoved, at: stalePoint),
            at: stalePoint,
            normalized: CGPoint(x: 0.25, y: 0.5),
            phase: .hover
        )
        XCTAssertEqual(actual.x, parkedBounds.minX + 200, accuracy: 0.5)
        XCTAssertEqual(actual.y, parkedBounds.minY + 300, accuracy: 0.5)
        XCTAssertEqual(recorder.events.count, 4, "激活 + (-1,-1) 按下/抬起 + mouseMoved")
        XCTAssertEqual(activationSubtype(recorder.events[0]), 1)
        XCTAssertEqual(recorder.events[3].type, .mouseMoved)
        XCTAssertEqual(recorder.local(recorder.events[3]), CGPoint(x: 200, y: 300))

        // 2. 代理窗口失焦：立即发送 appKitDefined(active: false) 反激活，防止停泊 App 劫持源 Mac 快捷键。
        recorder.clear()
        target.setRemoteFocused(false)
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertEqual(activationSubtype(recorder.events[0]), 2)
    }

    func test_remote_focused_primes_immediately_and_reprimes_after_front_loss() {
        let (target, recorder) = makeTarget(front: false)
        // 1. setRemoteFocused(true) 即使尚未收到任何 hover/click 也立即发激活 + (-1,-1) 垫击
        target.setRemoteFocused(true)
        XCTAssertEqual(recorder.events.count, 3)
        XCTAssertEqual(activationSubtype(recorder.events[0]), 1)
        XCTAssertEqual(recorder.events[1].type, .leftMouseDown)
        XCTAssertEqual(recorder.events[2].type, .leftMouseUp)

        // 2. 模拟交接停泊瞬间：App 先在前台（front == true）随后 yieldFocusFromParkedWindow 让出前台（front == false）
        recorder.clear()
        target.frontApplicationChanged(to: pid)
        target.frontApplicationChanged(to: pid + 100)
        target.reprimeIfRemoteFocused()
        XCTAssertEqual(recorder.events.count, 3, "让出前台后若远端代理窗仍获焦，reprimeIfRemoteFocused 必须立即补发激活")
        XCTAssertEqual(activationSubtype(recorder.events[0]), 1)
    }

    func test_suppress_deactivation_blocks_stale_finish_during_window_return() {
        let isolatedWindowID: UInt32 = 9042
        let recorder = Recorder()
        recorder.windows = [window(isolatedWindowID, CGRect(x: 100, y: 200, width: 800, height: 600))]
        let target = RemoteWindowInputTarget(windowID: isolatedWindowID, pid: pid, isFront: false, source: nil, hooks: recorder.hooks)
        target.setRemoteFocused(true)
        XCTAssertTrue(target.isPrimed)
        recorder.clear()

        // 归还开始时抑制反激活：即使代理进程关闭触发 setRemoteFocused(false)/finish()，也不能向刚归还的 App 注入假失焦事件。
        RemoteWindowInputTarget.suppressDeactivation(forWindowID: isolatedWindowID, durationNanos: 2_000_000_000)
        target.setRemoteFocused(false)
        XCTAssertFalse(target.isPrimed)
        XCTAssertTrue(recorder.events.isEmpty, "归还窗口期绝不向刚切回前台的原生 App 注入 appKitDefined(active: false)")
    }
}
