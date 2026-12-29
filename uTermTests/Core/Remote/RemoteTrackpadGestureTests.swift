import CoreGraphics
import XCTest
@testable import uTerm

final class RemoteTrackpadGestureTests: XCTestCase {
    private var gesture = RemoteTrackpadGesture()

    override func setUp() {
        super.setUp()
        gesture = RemoteTrackpadGesture()
    }

    private func touch(_ id: Int, _ x: CGFloat, _ y: CGFloat = 100) -> RemoteTrackpadTouch {
        RemoteTrackpadTouch(id: id, location: CGPoint(x: x, y: y))
    }

    // MARK: - 单指

    func test_tap_clicks_left() {
        XCTAssertEqual(gesture.update([touch(1, 100)], at: 0), [])
        XCTAssertEqual(gesture.update([], at: 0.08), [.click(.left)])
    }

    func test_slow_small_movement_moves_pointer_and_never_presses() {
        XCTAssertEqual(gesture.update([touch(1, 100)], at: 0), [])
        XCTAssertEqual(gesture.update([touch(1, 102)], at: 0.2), [], "阈值内不动光标")
        let moved = gesture.update([touch(1, 104)], at: 0.3)
        guard case .movePointer(let delta, _)? = moved.first else { return XCTFail("应开始移动光标: \(moved)") }
        XCTAssertEqual(delta.width, 4, "越过阈值时把攒下的位移一起发，不丢")
        XCTAssertEqual(gesture.tick(at: 1), [], "已判定成移动，时间到了也不会按下左键")
        XCTAssertEqual(gesture.update([], at: 1.1), [], "抬起不算点击")
    }

    func test_pointer_movement_reports_each_step() {
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.update([touch(1, 110)], at: 0.05)
        let actions = gesture.update([touch(1, 113, 102)], at: 0.1)
        guard case .movePointer(let delta, let speed)? = actions.first else { return XCTFail("\(actions)") }
        XCTAssertEqual(delta, CGSize(width: 3, height: 2))
        XCTAssertGreaterThan(speed, 0)
    }

    // MARK: - 指针加速看的手指速度

    /// 每 1/120 秒一个位置，返回每一步报的速度。
    private func speeds(_ positions: [CGFloat], from start: TimeInterval = 0) -> [CGFloat] {
        positions.enumerated().flatMap { index, x in
            gesture.update([touch(1, x)], at: start + Double(index) / 120).compactMap {
                if case .movePointer(_, let speed) = $0 { speed } else { nil }
            }
        }
    }

    func test_speed_stays_steady_through_a_reversal() {
        // 每步 4 点 = 480 点/秒，走 12 步掉头。按净位移算，掉头前后会跌到接近 0，光标跟着一顿。
        let out = (0...12).map { CGFloat($0) * 4 + 100 }, back = (1...12).map { 148 - CGFloat($0) * 4 }
        let reported = speeds(out + back)
        XCTAssertEqual(reported.count, 24)
        for speed in reported { XCTAssertEqual(speed, 480, accuracy: 1) }
    }

    func test_pause_before_moving_does_not_slow_the_start() {
        // 落指、停 0.15 秒再走：第一步不知道走了多久，量不出；从第二步起就该是真实速度（480 点/秒）。
        _ = gesture.update([touch(1, 100)], at: 0)
        let reported = speeds((1...8).map { 100 + CGFloat($0) * 4 }, from: 0.15)
        for speed in reported.dropFirst() { XCTAssertEqual(speed, 480, accuracy: 1) }
    }

    func test_a_hiccup_while_sliding_does_not_lose_speed() {
        // 480 点/秒滑着，主线程卡了 50 ms，攒下的 24 点一次送到：仍按 480 算，光标不掉队。
        _ = speeds((0...10).map { 100 + CGFloat($0) * 4 })
        let late = gesture.update([touch(1, 164)], at: 16.0 / 120)
        guard case .movePointer(_, let speed)? = late.first else { return XCTFail("\(late)") }
        XCTAssertEqual(speed, 480, accuracy: 1)
    }

    func test_lifting_the_finger_forgets_how_slow_it_ended() {
        // 慢慢收尾（60 点/秒）后抬手，马上再落指快划：第二划不能带着上一划的慢。
        _ = speeds((0...20).map { 100 + CGFloat($0) * 0.5 })
        _ = gesture.update([], at: 21.0 / 120)
        _ = gesture.update([touch(1, 100)], at: 22.0 / 120)
        let next = speeds((1...6).map { 100 + CGFloat($0) * 4 }, from: 23.0 / 120)
        for speed in next { XCTAssertEqual(speed, 480, accuracy: 1) }
    }

    func test_speed_drops_at_once_when_the_finger_brakes() {
        // 480 点/秒突然降到 120 点/秒：两步之内就得跟上，不能还按 50 ms 的平均算。
        _ = speeds((0...12).map { 100 + CGFloat($0) * 4 })
        let braking = speeds((1...4).map { 148 + CGFloat($0) }, from: 13.0 / 120)
        XCTAssertLessThan(braking[1], 200, "\(braking)")
        XCTAssertEqual(braking[2], 120, accuracy: 1)
    }

    func test_speed_follows_a_finger_that_slows_down() {
        _ = speeds((0...12).map { 100 + CGFloat($0) * 4 })
        let slow = speeds((1...8).map { 148 + CGFloat($0) * 0.5 }, from: 13.0 / 120)
        XCTAssertEqual(slow.last ?? 0, 60, accuracy: 1, "50 ms 之前的快速不再算数")
    }

    func test_hold_presses_left_and_subsequent_moves_drag() {
        XCTAssertEqual(gesture.update([touch(1, 100)], at: 0), [])
        XCTAssertTrue(gesture.needsTick, "要靠计时按下，画布不能停拍")
        XCTAssertEqual(gesture.tick(at: 0.44), [])
        XCTAssertEqual(gesture.tick(at: RemoteTrackpadGesture.holdDuration), [.dragBegan])
        XCTAssertFalse(gesture.needsTick)
        XCTAssertEqual(gesture.tick(at: 3), [], "只按下一次")
        XCTAssertEqual(gesture.update([touch(1, 102)], at: 0.5), [], "晃动在阈值内不算拖")
        guard case .dragMoved(let delta, _, _)? = gesture.update([touch(1, 106)], at: 0.55).first else {
            return XCTFail("越过阈值后开始拖拽")
        }
        XCTAssertEqual(delta.width, 6, "越过阈值时把攒下的位移一起发")
        XCTAssertEqual(gesture.update([], at: 0.6), [.dragEnded])
    }

    func test_tap_works_right_up_to_the_hold() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.44), [])
        XCTAssertEqual(gesture.update([], at: 0.445), [.click(.left)], "按满之前抬起都是单击，没有空档")
    }

    func test_stopping_momentum_with_one_finger_does_not_press_left() {
        gesture.suppressNextTap()
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertFalse(gesture.needsTick)
        XCTAssertEqual(gesture.tick(at: 1), [])
        XCTAssertEqual(gesture.update([], at: 1.1), [])

        gesture.suppressNextTap()
        _ = gesture.update([touch(2, 100)], at: 2)
        guard case .movePointer? = gesture.update([touch(2, 110)], at: 2.05).first else {
            return XCTFail("停住惯性后接着滑仍应移动光标")
        }
    }

    func test_tap_whose_lift_arrives_late_still_clicks() {
        // 抬手事件被父视图的手势识别器扣住、晚于按住时长才送到：计时到点时手指其实已经抬起。
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.5, fingerLifted: true), [])
        XCTAssertTrue(gesture.needsTick)
        XCTAssertEqual(gesture.update([], at: 1), [.click(.left)], "按知道它抬起的那一刻算，不按事件送到的时刻")
        XCTAssertFalse(gesture.needsTick)
    }

    func test_drag_survives_a_second_finger_until_the_first_lifts() {
        startDrag()
        XCTAssertEqual(gesture.update([touch(1, 105), touch(2, 200)], at: 0.6), [])
        XCTAssertEqual(gesture.update([touch(2, 200)], at: 0.7), [.dragEnded])
        XCTAssertEqual(gesture.update([touch(2, 210)], at: 0.8), [], "第二根手指抬起前不接受新手势")
        XCTAssertEqual(gesture.update([], at: 0.9), [])
    }

    // MARK: - 点击之后

    func test_moving_right_after_a_tap_moves_the_pointer_instead_of_dragging() {
        // 真机日志：点一下、0.04–0.1 s 后接着滑。以前这会按住左键拖拽，把标题栏下的窗口拖走。
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.05), [.click(.left)])
        _ = gesture.update([touch(2, 100)], at: 0.09)
        guard case .movePointer? = gesture.update([touch(2, 110)], at: 0.12).first else {
            return XCTFail("点完接着滑是移动光标")
        }
        XCTAssertEqual(gesture.update([], at: 0.3), [])
    }

    // MARK: - 轻点两下拖移

    /// 点一下（0–0.05 s），0.1 s 时在原处又按下。
    private func tapThenPress(at x: CGFloat = 100) {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.05), [.click(.left)])
        XCTAssertEqual(gesture.update([touch(2, x)], at: 0.1), [])
    }

    func test_tap_then_press_drags_without_waiting_for_the_full_press() {
        tapThenPress()
        XCTAssertEqual(gesture.tick(at: 0.23), [], "停住了：还不知道是拖还是双击，先不按下")
        let actions = gesture.update([touch(2, 108)], at: 0.24)
        XCTAssertEqual(actions.first, .dragBegan)
        guard case .dragMoved(let delta, _, _)? = actions.last else { return XCTFail("\(actions)") }
        XCTAssertEqual(delta.width, 8, "从停住的地方拖，判定用掉的位移不丢")
        XCTAssertEqual(gesture.update([], at: 0.5), [.dragEnded])
    }

    func test_tap_then_sliding_away_at_once_never_drags_even_slowly() {
        tapThenPress()
        _ = gesture.update([touch(2, 102.5)], at: 0.2)
        XCTAssertEqual(gesture.tick(at: 0.23), [], "该停住的时候已经在挪了")
        guard case .movePointer? = gesture.update([touch(2, 105)], at: 0.25).first else {
            return XCTFail("慢慢滑走也是移动光标")
        }
        XCTAssertEqual(gesture.update([], at: 0.5), [])
    }

    func test_slow_second_tap_is_still_a_click() {
        tapThenPress()
        XCTAssertEqual(gesture.tick(at: 0.23), [])
        XCTAssertEqual(gesture.tick(at: 0.54), [])
        XCTAssertEqual(gesture.update([], at: 0.545), [.click(.left)])
    }

    func test_tap_then_holding_still_presses_left_at_hold_duration() {
        tapThenPress()
        XCTAssertEqual(gesture.tick(at: 0.23), [])
        XCTAssertTrue(gesture.needsTick, "进入 dragArmed 后继续按住仍要等长按到点")
        XCTAssertEqual(gesture.tick(at: 0.1 + RemoteTrackpadGesture.holdDuration), [.dragBegan])
        XCTAssertFalse(gesture.needsTick)
        XCTAssertEqual(gesture.update([], at: 0.7), [.dragEnded])
    }

    func test_press_far_from_or_long_after_the_tap_moves_the_pointer() {
        tapThenPress(at: 100 + RemoteTrackpadGesture.tapDragRadius + 1)
        _ = gesture.tick(at: 0.4)
        guard case .movePointer? = gesture.update([touch(2, 160)], at: 0.45).first else { return XCTFail("离得远，不是同一个动作") }

        gesture = RemoteTrackpadGesture()
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.update([], at: 0.05)
        _ = gesture.update([touch(2, 100)], at: 0.31)
        _ = gesture.tick(at: 0.6)
        guard case .movePointer? = gesture.update([touch(2, 110)], at: 0.65).first else { return XCTFail("隔得久，不是同一个动作") }
    }

    func test_second_finger_while_armed_scrolls_instead_of_dragging() {
        tapThenPress()
        _ = gesture.tick(at: 0.23)
        XCTAssertEqual(gesture.update([touch(2, 100), touch(3, 160)], at: 0.3), [])
        let actions = gesture.update([touch(2, 100, 120), touch(3, 160, 120)], at: 0.35)
        XCTAssertEqual(actions.first, .scrollBegan)
    }

    func test_touch_screen_mode_has_no_tap_drag() {
        gesture.mode = .touch
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.update([], at: 0.05)
        _ = gesture.update([touch(2, 100)], at: 0.1)
        XCTAssertEqual(gesture.tick(at: 0.3), [])
        guard case .pointerJumped? = gesture.update([touch(2, 130)], at: 0.35).first else { return XCTFail("应是滚动") }
    }

    // MARK: - 左键按着的时候

    /// 长按拖起来：第 1 根手指按着，此刻在 105（结束在 t = 0，后续用例从正时刻接着测）。
    private func startDrag() {
        _ = gesture.update([touch(1, 100)], at: -0.5)
        XCTAssertEqual(gesture.tick(at: -0.5 + RemoteTrackpadGesture.holdDuration), [.dragBegan])
        guard case .dragMoved? = gesture.update([touch(1, 105)], at: 0).first else {
            return XCTFail("长按后移动应开始拖拽")
        }
    }

    func test_every_step_is_followed_once_dragging() {
        startDrag()
        guard case .dragMoved(let delta, _, _)? = gesture.update([touch(1, 106)], at: 0.25).first else { return XCTFail("应在拖") }
        XCTAssertEqual(delta.width, 1)
    }

    func test_another_finger_can_carry_the_drag_while_the_first_holds() {
        startDrag()
        XCTAssertEqual(gesture.update([touch(1, 105), touch(2, 200)], at: 0.55), [])
        let moved = gesture.update([touch(1, 105), touch(2, 230)], at: 0.6)
        guard case .dragMoved(let delta, _, let location)? = moved.first else { return XCTFail("\(moved)") }
        XCTAssertEqual(delta.width, 30)
        XCTAssertEqual(location.x, 230, "靠边自动走看的是正在拖的这根手指")
        XCTAssertEqual(gesture.update([touch(1, 105)], at: 0.65),
                       [.dragMoved(.zero, speed: 0, location: CGPoint(x: 105, y: 100))], "它抬起：位置换回按住的那根，左键不松")
        XCTAssertEqual(gesture.update([touch(1, 105), touch(3, 200)], at: 0.75), [], "挪回来接着拖，光标不跳")
        guard case .dragMoved(let again, _, _)? = gesture.update([touch(1, 105), touch(3, 210)], at: 0.8).first else {
            return XCTFail("应接着拖")
        }
        XCTAssertEqual(again.width, 10)
        XCTAssertEqual(gesture.update([], at: 0.95), [.dragEnded])
    }

    func test_lifting_and_landing_again_during_a_drag_starts_the_speed_over() {
        startDrag()
        // 另一根手指慢慢拖（60 点/秒）、抬起，立刻又落下快拖（480 点/秒）。
        func drag(_ id: Int, _ x: CGFloat, at time: TimeInterval) -> CGFloat? {
            let actions = gesture.update([touch(1, 105), touch(id, x)], at: time)
            if case .dragMoved(_, let speed, _)? = actions.first { return speed }
            return nil
        }
        for frame in 0...12 { _ = drag(2, 200 + CGFloat(frame) * 0.5, at: 0.3 + Double(frame) / 120) }
        _ = gesture.update([touch(1, 105)], at: 0.3 + 13.0 / 120)
        XCTAssertNil(drag(3, 200, at: 0.3 + 14.0 / 120), "落下不动")
        for frame in 1...5 {
            XCTAssertEqual(drag(3, 200 + CGFloat(frame) * 4, at: 0.3 + Double(14 + frame) / 120) ?? 0, 480, accuracy: 1,
                           "第 \(frame) 帧")
        }
    }

    func test_two_fingers_moving_together_do_not_drag_twice_as_far() {
        startDrag()
        _ = gesture.update([touch(1, 105), touch(2, 200)], at: 0.55)
        guard case .dragMoved(let delta, _, _)? = gesture.update([touch(1, 125), touch(2, 220)], at: 0.6).first else {
            return XCTFail("应在拖")
        }
        XCTAssertEqual(delta.width, 20)
    }

    func test_long_press_released_without_moving_still_chains_tap_drag() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: RemoteTrackpadGesture.holdDuration), [.dragBegan])
        XCTAssertEqual(gesture.update([], at: 0.5), [.dragEnded])
        _ = gesture.update([touch(2, 100)], at: 0.6)
        XCTAssertEqual(gesture.tick(at: 0.73), [])
        XCTAssertEqual(gesture.update([touch(2, 108)], at: 0.75).first, .dragBegan)
        XCTAssertEqual(gesture.update([], at: 0.8), [.dragEnded])
    }

    func test_quick_tap_right_after_a_swipe_clicks() {
        // 滑到目标上马上点：第一下就要点到。
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.update([touch(1, 130)], at: 0.05)
        XCTAssertEqual(gesture.update([], at: 0.3), [])
        _ = gesture.update([touch(2, 130)], at: 0.37)
        XCTAssertEqual(gesture.update([], at: 0.42), [.click(.left)])
    }

    func test_two_quick_taps_stay_two_clicks() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.08), [.click(.left)])
        _ = gesture.update([touch(2, 100)], at: 0.2)
        XCTAssertEqual(gesture.update([], at: 0.28), [.click(.left)])
    }

    // MARK: - 双指

    func test_two_finger_tap_clicks_right_even_when_fingers_lift_apart() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.update([touch(2, 160)], at: 0.08), [])
        XCTAssertEqual(gesture.update([], at: 0.12), [.click(.right)])
    }

    func test_second_finger_arriving_late_still_counts_as_two_finger_tap() {
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0.03)
        XCTAssertEqual(gesture.update([], at: 0.1), [.click(.right)])
    }

    // MARK: - 双指按住 = 按下右键
    // 2026-12-22 user：「长按没反应」「思考一下触摸板是怎么工作的」。触控板上右键是两指按下，按多久都算，
    // 菜单在按着的时候就弹出来，松手才抬起；以前只认 0.35 秒内的轻点，按久一点什么都不发生。

    func test_two_finger_hold_presses_right_until_the_fingers_lift() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertTrue(gesture.needsTick, "要靠计时按下，画布不能停拍")
        XCTAssertEqual(gesture.tick(at: 0.49), [])
        XCTAssertEqual(gesture.tick(at: 0.5), [.rightPressBegan])
        XCTAssertFalse(gesture.needsTick)
        XCTAssertEqual(gesture.tick(at: 3), [], "只按下一次")
        XCTAssertEqual(gesture.update([touch(2, 160)], at: 3.1), [.dragEnded])
        XCTAssertEqual(gesture.update([], at: 3.2), [], "抬起第二根不再有动作")
    }

    /// 轻点和按住之间没有空档：抬得早是点一下，再久就已经按下了。
    func test_two_finger_tap_works_right_up_to_the_hold() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.45), [])
        XCTAssertEqual(gesture.update([touch(1, 100)], at: 0.48), [])
        XCTAssertEqual(gesture.tick(at: 0.55), [], "已经抬起一根，不能再按下")
        XCTAssertEqual(gesture.update([], at: 0.6), [.click(.right)])
    }

    func test_one_finger_left_resting_after_a_two_finger_tap_does_not_click() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        _ = gesture.update([touch(1, 100)], at: 0.1)
        XCTAssertEqual(gesture.update([], at: 2), [])
    }

    /// 按着右键滑：指针跟着走，菜单项逐个高亮。松手时手指滚一下的那几个点不算，免得误选菜单项。
    func test_sliding_while_holding_right_moves_the_pointer() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        _ = gesture.tick(at: 0.5)
        XCTAssertEqual(gesture.update([touch(1, 104), touch(2, 164)], at: 0.6), [])
        XCTAssertEqual(gesture.update([touch(1, 112), touch(2, 172)], at: 0.61), [])
        guard case .dragMoved(let delta, _, _)? = gesture.update([touch(1, 120), touch(2, 180)], at: 0.62).first else {
            return XCTFail("应是按着右键移动")
        }
        XCTAssertEqual(delta, CGSize(width: 8, height: 0))
        XCTAssertEqual(gesture.update([], at: 0.7), [.dragEnded])
    }

    func test_two_finger_hold_does_not_press_once_the_fingers_moved_or_lifted() {
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = gesture.update([touch(1, 100), touch(2, 210)], at: 0.05)
        XCTAssertEqual(gesture.tick(at: 1), [], "已经在动：等着看是滚动还是捏合")

        var lifted = RemoteTrackpadGesture()
        _ = lifted.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(lifted.tick(at: 0.5, fingerLifted: true), [], "手指已经抬起、事件还没送到")
        XCTAssertEqual(lifted.update([], at: 0.52), [.click(.right)])
    }

    func test_stopping_momentum_with_two_fingers_does_not_press_right() {
        gesture.suppressNextTap()
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.tick(at: 1), [])
        XCTAssertEqual(gesture.update([], at: 1.1), [])
    }

    func test_cancel_releases_the_right_press() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        _ = gesture.tick(at: 0.5)
        XCTAssertEqual(gesture.cancel(), [.dragEnded])
    }

    func test_parallel_fingers_scroll_and_ignore_later_spread_changes() {
        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 100)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100, 103), touch(2, 160, 103)], at: 0.02), [], "判定前不发滚动")
        XCTAssertEqual(gesture.update([touch(1, 100, 110), touch(2, 160, 110)], at: 0.05),
                       [.scrollBegan, .scrollMoved(CGSize(width: 0, height: 10))], "判定用掉的位移要补上，内容才跟手")
        XCTAssertEqual(gesture.update([touch(1, 100, 120), touch(2, 160, 120)], at: 0.1),
                       [.scrollMoved(CGSize(width: 0, height: 10))])
        // 滚动很长一段后双指间距变了 50%：锁定在滚动，不会切成缩放。
        let later = gesture.update([touch(1, 85, 130), touch(2, 175, 130)], at: 0.15)
        XCTAssertEqual(later, [.scrollMoved(CGSize(width: 0, height: 10))])
    }

    func test_scroll_end_reports_velocity_only_when_fingers_are_still_moving() {
        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 100)], at: 0)
        _ = gesture.update([touch(1, 100, 110), touch(2, 160, 110)], at: 0.01)
        _ = gesture.update([touch(1, 100, 120), touch(2, 160, 120)], at: 0.02)
        _ = gesture.update([touch(1, 100, 130), touch(2, 160, 130)], at: 0.03)
        guard case .scrollEnded(let velocity)? = gesture.update([], at: 0.04).first else {
            return XCTFail("应结束滚动")
        }
        XCTAssertEqual(velocity.y, 1000, accuracy: 0.001)

        var paused = RemoteTrackpadGesture()
        _ = paused.update([touch(1, 100, 100), touch(2, 160, 100)], at: 0)
        _ = paused.update([touch(1, 100, 110), touch(2, 160, 110)], at: 0.01)
        _ = paused.update([touch(1, 100, 120), touch(2, 160, 120)], at: 0.02)
        XCTAssertEqual(paused.update([], at: 0.5), [.scrollEnded(velocity: .zero)], "停住再抬手不带惯性")
    }

    func test_pinch_never_scrolls_and_zooms_without_a_jump() {
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 95), touch(2, 205)], at: 0.05), [],
                       "判定点本身不缩放：判定用掉的 10% 不会一次补上")
        let actions = gesture.update([touch(1, 95 - 5.5), touch(2, 205 + 5.5)], at: 0.1)
        guard case .zoomed(let factor, let anchor)? = actions.first else { return XCTFail("\(actions)") }
        XCTAssertEqual(factor, 121.0 / 110.0, accuracy: 0.001)
        XCTAssertEqual(anchor.x, 150)
        XCTAssertEqual(actions.count, 1, "中心没动就不平移")
    }

    func test_one_stationary_finger_pinch_is_pinch_not_scroll() {
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100), touch(2, 210)], at: 0.05), [], "另一根可能只是晚起步，先等等")
        // 沿连线走：两指并排横着滚、后面那根没跟上也是这样，多等到 32pt。
        XCTAssertEqual(gesture.update([touch(1, 100), touch(2, 220)], at: 0.1), [])
        XCTAssertEqual(gesture.update([touch(1, 100), touch(2, 230)], at: 0.15), [])
        XCTAssertEqual(gesture.update([touch(1, 100), touch(2, 235)], at: 0.18), [], "判定点本身不缩放")
        guard case .zoomed? = gesture.update([touch(1, 100), touch(2, 245)], at: 0.2).first else {
            return XCTFail("单指不动的捏合也算捏合")
        }
    }

    /// 支点那根手指被另一根推着往反方向挪了一两个点（捏合时常见）：不算跟着走，仍是捏合。
    func test_anchor_finger_drifting_against_the_mover_stays_pinch() {
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = gesture.update([touch(1, 99), touch(2, 220)], at: 0.05)
        XCTAssertEqual(gesture.update([touch(1, 98), touch(2, 235)], at: 0.1), [], "判定点本身不缩放")
        guard case .zoomed? = gesture.update([touch(1, 98), touch(2, 245)], at: 0.15).first else {
            return XCTFail("支点反向微动仍是捏合")
        }
    }

    func test_pinch_with_moving_center_also_pans() {
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = gesture.update([touch(1, 95), touch(2, 205)], at: 0.05)
        let actions = gesture.update([touch(1, 105), touch(2, 225)], at: 0.1)
        XCTAssertEqual(actions.last, .panned(CGSize(width: 15, height: 0)))
    }

    // MARK: - 滚动与捏合的区分（真实手指不会同时起步）

    func test_scroll_with_a_late_second_finger_on_a_diagonal_stays_scroll() {
        // 手指呈 45° 摆放，一起往右下滑，第二根晚起步：只看间距变化会误判成捏合。
        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 160)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 108, 108), touch(2, 160, 160)], at: 0.02), [],
                       "只有一根在动时还不能下结论")
        XCTAssertEqual(gesture.update([touch(1, 112, 112), touch(2, 164, 164)], at: 0.04).first, .scrollBegan,
                       "第二根跟上后方向一致，就是滚动")
    }

    func test_scroll_with_uneven_fingers_along_their_axis_stays_scroll() {
        // 手指左右摆放、横向滚动，前一根比后一根走得多：间距变化和整体位移一样大。
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 104), touch(2, 172)], at: 0.03).first, .scrollBegan)
    }

    func test_pinch_with_opposite_fingers_is_pinch_even_when_the_hand_drifts() {
        _ = gesture.update([touch(1, 100, 100), touch(2, 200, 100)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 94, 102), touch(2, 206, 102)], at: 0.03), [])
        guard case .zoomed? = gesture.update([touch(1, 90, 103), touch(2, 212, 103)], at: 0.06).first else {
            return XCTFail("反向张开就是捏合")
        }
    }

    func test_one_finger_moving_sideways_with_the_other_still_scrolls() {
        // 手指左右摆放，只有一根在上下走：间距几乎不变，不是捏合。
        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 100)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100, 112), touch(2, 160, 100)], at: 0.05), [])
        XCTAssertEqual(gesture.update([touch(1, 100, 118), touch(2, 160, 100)], at: 0.1).first, .scrollBegan)
    }

    // MARK: - 横向双指滚动（两指左右并排，横着走正好沿着两指连线）

    /// 两指同时起步、一起往右走：滚动，横向位移完整发出去。
    func test_side_by_side_fingers_moving_right_together_scroll_horizontally() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 108), touch(2, 168)], at: 0.03),
                       [.scrollBegan, .scrollMoved(CGSize(width: 8, height: 0))])
        XCTAssertEqual(gesture.update([touch(1, 118), touch(2, 178)], at: 0.06), [.scrollMoved(CGSize(width: 10, height: 0))])
    }

    func test_side_by_side_fingers_moving_left_together_scroll_horizontally() {
        _ = gesture.update([touch(1, 200), touch(2, 260)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 192), touch(2, 252)], at: 0.03),
                       [.scrollBegan, .scrollMoved(CGSize(width: -8, height: 0))])
    }

    /// 先后起步：前面那根（往外走，间距变大）先走了一大段，后面那根才跟上。
    func test_side_by_side_late_follower_moving_away_still_scrolls() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        for (step, x) in [168, 176, 184].enumerated() {
            XCTAssertEqual(gesture.update([touch(1, 100), touch(2, CGFloat(x))], at: 0.02 * Double(step + 1)), [],
                           "后面那根还没起步时不能判成捏合（右指走到 \(x)）")
        }
        let actions = gesture.update([touch(1, 106), touch(2, 190)], at: 0.1)
        XCTAssertEqual(actions.first, .scrollBegan, "跟上之后方向一致，是滚动：\(actions)")
    }

    /// 先后起步：后面那根（往里走，间距变小）先走，前面那根才跟上。
    func test_side_by_side_late_follower_moving_toward_still_scrolls() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        for (step, x) in [108, 116, 124].enumerated() {
            XCTAssertEqual(gesture.update([touch(1, CGFloat(x)), touch(2, 160)], at: 0.02 * Double(step + 1)), [],
                           "前面那根还没起步时不能判成捏合（左指走到 \(x)）")
        }
        let actions = gesture.update([touch(1, 130), touch(2, 166)], at: 0.1)
        XCTAssertEqual(actions.first, .scrollBegan, "跟上之后方向一致，是滚动：\(actions)")
    }

    /// 后面那根手指被摩擦带着只挪了一两个点（不到「起步」的 3pt），另一根已经走了一大段：仍是滚动。
    func test_side_by_side_sticky_follower_still_scrolls() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        var actions = gesture.update([touch(1, 102), touch(2, 168)], at: 0.02)
        actions += gesture.update([touch(1, 102.5), touch(2, 178)], at: 0.04)
        actions += gesture.update([touch(1, 102.8), touch(2, 186)], at: 0.06)
        actions += gesture.update([touch(1, 106), touch(2, 194)], at: 0.08)
        XCTAssertEqual(actions.first, .scrollBegan, "\(actions)")
        XCTAssertFalse(actions.contains { if case .zoomed = $0 { return true } else { return false } })
    }

    /// 反向用例：两指沿连线反向走（真正的捏合），同时起步与先后起步都还是捏合。
    func test_side_by_side_fingers_moving_apart_along_their_line_pinch() {
        _ = gesture.update([touch(1, 100), touch(2, 160)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 96), touch(2, 164)], at: 0.03), [], "判定点本身不缩放")
        guard case .zoomed? = gesture.update([touch(1, 90), touch(2, 170)], at: 0.06).first else {
            return XCTFail("同时起步的反向张开是捏合")
        }

        var late = RemoteTrackpadGesture()
        _ = late.update([touch(1, 100), touch(2, 160)], at: 0)
        _ = late.update([touch(1, 100), touch(2, 172)], at: 0.02)
        XCTAssertEqual(late.update([touch(1, 94), touch(2, 180)], at: 0.04), [], "另一根反向起步：判成捏合，判定点不缩放")
        guard case .zoomed? = late.update([touch(1, 90), touch(2, 186)], at: 0.06).first else {
            return XCTFail("先后起步的反向张开也是捏合")
        }

        var closing = RemoteTrackpadGesture()
        _ = closing.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = closing.update([touch(1, 106), touch(2, 194)], at: 0.03)
        guard case .zoomed? = closing.update([touch(1, 112), touch(2, 188)], at: 0.06).first else {
            return XCTFail("相向合拢是捏合")
        }
    }

    func test_two_fingers_that_moved_do_not_right_click_on_lift() {
        // 捏合刚开始就抬手：手指已经明显动过，不是双指轻点。
        _ = gesture.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = gesture.update([touch(1, 100), touch(2, 210)], at: 0.05)
        XCTAssertEqual(gesture.update([], at: 0.1), [])

        var released = RemoteTrackpadGesture()
        _ = released.update([touch(1, 100), touch(2, 200)], at: 0)
        _ = released.update([touch(1, 100), touch(2, 210)], at: 0.05)
        XCTAssertEqual(released.update([touch(1, 100)], at: 0.08), [])
        XCTAssertEqual(released.update([], at: 0.1), [])
    }

    // MARK: - 惯性与中断

    func test_touch_that_stops_momentum_does_not_click() {
        gesture.suppressNextTap()
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.05), [])
        _ = gesture.update([touch(2, 100)], at: 1)
        XCTAssertEqual(gesture.update([], at: 1.05), [.click(.left)], "只吞掉那一下")
    }

    func test_touch_that_stops_momentum_can_still_start_a_scroll() {
        gesture.suppressNextTap()
        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 100)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100, 110), touch(2, 160, 110)], at: 0.05).first, .scrollBegan)
    }

    func test_cancel_ends_active_gestures_without_clicking() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.cancel(), [], "待定的单击被系统收走不算点击")

        startDrag()
        XCTAssertEqual(gesture.cancel(), [.dragEnded])

        _ = gesture.update([touch(1, 100, 100), touch(2, 160, 100)], at: 3)
        _ = gesture.update([touch(1, 100, 110), touch(2, 160, 110)], at: 3.05)
        XCTAssertEqual(gesture.cancel(), [.scrollEnded(velocity: .zero)])
    }

    func test_three_fingers_do_nothing_until_all_lift() {
        _ = gesture.update([touch(1, 100), touch(2, 150), touch(3, 200)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 120), touch(2, 170)], at: 0.05), [])
        XCTAssertEqual(gesture.update([touch(1, 120)], at: 0.06), [])
        XCTAssertEqual(gesture.update([], at: 0.07), [])
        _ = gesture.update([touch(4, 100)], at: 1)
        XCTAssertEqual(gesture.update([], at: 1.05), [.click(.left)])
    }

    // MARK: - 三指扫动

    private func three(_ dx: CGFloat, _ dy: CGFloat = 0, ids: [Int] = [1, 2, 3]) -> [RemoteTrackpadTouch] {
        [touch(ids[0], 100 + dx, 300 + dy), touch(ids[1], 150 + dx, 290 + dy), touch(ids[2], 200 + dx, 310 + dy)]
    }

    func test_three_finger_swipe_fires_once_in_the_finger_direction() {
        let cases: [(CGFloat, CGFloat, RemoteSwipeDirection)] = [
            (-60, 5, .left), (60, -5, .right), (4, -60, .up), (-4, 60, .down),
        ]
        for (dx, dy, direction) in cases {
            var gesture = RemoteTrackpadGesture()
            XCTAssertEqual(gesture.update(three(0), at: 0), [])
            XCTAssertEqual(gesture.update(three(dx / 2, dy / 2), at: 0.05), [], "没走够 \(direction)")
            XCTAssertEqual(gesture.update(three(dx, dy), at: 0.1), [.swiped(direction)])
            XCTAssertEqual(gesture.update(three(dx * 3, dy * 3), at: 0.15), [], "一次接触只扫一次")
            XCTAssertEqual(gesture.update(Array(three(dx * 3, dy * 3).prefix(1)), at: 0.2), [])
            XCTAssertEqual(gesture.update([], at: 0.25), [], "抬手不算点击")
            _ = gesture.update([touch(9, 100)], at: 1)
            XCTAssertEqual(gesture.update([], at: 1.05), [.click(.left)], "抬手后照常接受新手势")
        }
    }

    func test_three_fingers_landing_one_by_one_still_swipe() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        _ = gesture.update([touch(1, 101, 300), touch(2, 150, 290)], at: 0.02)
        XCTAssertEqual(gesture.update(three(2), at: 0.04), [])
        XCTAssertEqual(gesture.update(three(-50), at: 0.1), [.swiped(.left)])
    }

    func test_third_finger_after_pointer_started_moving_still_swipes() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        let moved = gesture.update([touch(1, 106, 300)], at: 0.02)
        guard case .movePointer? = moved.first else { return XCTFail("第一根先动了光标: \(moved)") }
        _ = gesture.update([touch(1, 106, 300), touch(2, 150, 290), touch(3, 200, 310)], at: 0.04)
        let swiped = gesture.update([touch(1, 166, 300), touch(2, 210, 290), touch(3, 260, 310)], at: 0.1)
        XCTAssertEqual(swiped, [.swiped(.right)])
    }

    func test_short_three_finger_touch_does_nothing() {
        _ = gesture.update(three(0), at: 0)
        XCTAssertEqual(gesture.update(three(20, 3), at: 0.05), [])
        XCTAssertEqual(gesture.update([], at: 0.1), [], "三指轻点不点击")
    }

    func test_diagonal_three_finger_swipe_does_nothing() {
        _ = gesture.update(three(0), at: 0)
        XCTAssertEqual(gesture.update(three(50, 45), at: 0.1), [])
        XCTAssertEqual(gesture.update([], at: 0.15), [])
    }

    func test_lifting_a_finger_before_the_swipe_cancels_it() {
        _ = gesture.update(three(0), at: 0)
        _ = gesture.update(Array(three(10).prefix(2)), at: 0.05)
        XCTAssertEqual(gesture.update([touch(1, 40, 300), touch(2, 90, 290)], at: 0.1), [], "剩两指不改判滚动")
        XCTAssertEqual(gesture.update([], at: 0.15), [])
    }

    // MARK: - 三指轻点、四指扫动

    func test_three_finger_tap_fires_once_after_all_fingers_lift() {
        _ = gesture.update(three(0), at: 0)
        XCTAssertEqual(gesture.update(three(4, 3), at: 0.05), [], "手指晃几个点不算动")
        XCTAssertEqual(gesture.update(Array(three(4, 3).prefix(2)), at: 0.1), [])
        XCTAssertEqual(gesture.update(Array(three(4, 3).prefix(1)), at: 0.12), [])
        XCTAssertEqual(gesture.update([], at: 0.14), [.threeFingerTapped])
        _ = gesture.update(three(0, ids: [4, 5, 6]), at: 1)
        XCTAssertEqual(gesture.update([], at: 1.1), [.threeFingerTapped], "三根一起抬起也算")
        _ = gesture.update([touch(9, 100)], at: 2)
        XCTAssertEqual(gesture.update([], at: 2.05), [.click(.left)], "之后照常接受新手势")
    }

    func test_three_finger_tap_needs_to_be_quick_and_still() {
        _ = gesture.update(three(0), at: 0)
        XCTAssertEqual(gesture.update([], at: 0.6), [], "放久了")
        _ = gesture.update(three(0), at: 1)
        _ = gesture.update(three(25), at: 1.05)
        _ = gesture.update(three(0), at: 1.1)
        XCTAssertEqual(gesture.update([], at: 1.15), [], "动过又回到原处")
        _ = gesture.update(three(0), at: 2)
        _ = gesture.update(Array(three(0).prefix(2)), at: 2.05)
        _ = gesture.update(three(0, ids: [1, 2, 8]), at: 2.1)
        XCTAssertEqual(gesture.update([], at: 2.15), [], "抬起一根又落下一根")
        gesture.suppressNextTap()
        _ = gesture.update(three(0), at: 3)
        XCTAssertEqual(gesture.update([], at: 3.1), [], "用来停住惯性的那一下")
    }

    private func four(_ dx: CGFloat, _ dy: CGFloat = 0) -> [RemoteTrackpadTouch] {
        three(dx, dy) + [touch(4, 250 + dx, 300 + dy)]
    }

    func test_four_finger_swipe_fires_once_and_is_not_a_three_finger_swipe() {
        let cases: [(CGFloat, CGFloat, RemoteSwipeDirection)] = [
            (-60, 5, .left), (60, -5, .right), (4, -60, .up), (-4, 60, .down),
        ]
        for (dx, dy, direction) in cases {
            var gesture = RemoteTrackpadGesture()
            XCTAssertEqual(gesture.update(four(0), at: 0), [])
            XCTAssertEqual(gesture.update(four(dx, dy), at: 0.1), [.fourFingerSwiped(direction)])
            XCTAssertEqual(gesture.update(four(dx * 3, dy * 3), at: 0.15), [])
            XCTAssertEqual(gesture.update([], at: 0.2), [])
        }
    }

    func test_fourth_finger_landing_late_makes_it_four() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        _ = gesture.update(three(1), at: 0.02)
        XCTAssertEqual(gesture.update(four(8), at: 0.04), [])
        XCTAssertEqual(gesture.update(four(-60), at: 0.1), [.fourFingerSwiped(.left)])
    }

    func test_four_finger_tap_and_five_fingers_do_nothing() {
        _ = gesture.update(four(0), at: 0)
        XCTAssertEqual(gesture.update([], at: 0.1), [])
        _ = gesture.update(four(0) + [touch(5, 300, 300)], at: 1)
        XCTAssertEqual(gesture.update(four(-80) + [touch(5, 220, 300)], at: 1.1), [])
        XCTAssertEqual(gesture.update([], at: 1.2), [])
    }

    /// 每个按下都要有对应的抬起，⌘ 最后松开：App 切换器等它松开才切过去。
    func test_system_action_strokes_leave_no_key_down() {
        for strokes in RemoteSystemAction.allCases.compactMap({ $0.defaultShortcut.strokes }) + [RemoteSwipeDirection.appSwitchStrokes] {
            var held: Set<UInt16> = []
            for stroke in strokes {
                if stroke.down { XCTAssertTrue(held.insert(stroke.code).inserted) } else { XCTAssertNotNil(held.remove(stroke.code)) }
            }
            XCTAssertTrue(held.isEmpty)
        }
        XCTAssertEqual(RemoteSwipeDirection.appSwitchStrokes.last,
                       RemoteKeyStroke(code: RemoteKeyMap.Key.command, down: false, modifiers: []))
    }

    func test_swipes_map_to_system_actions() {
        XCTAssertEqual(RemoteSwipeDirection.left.action, .desktopRight, "手指往左 = 去右边的桌面")
        XCTAssertEqual(RemoteSwipeDirection.right.action, .desktopLeft)
        XCTAssertEqual(RemoteSwipeDirection.up.action, .missionControl)
        XCTAssertEqual(RemoteSwipeDirection.down.action, .appWindows)
        XCTAssertEqual(RemoteSwipeDirection.up.fourFingerAction, .spotlight)
        XCTAssertEqual(RemoteSwipeDirection.down.fourFingerAction, .showDesktop)
        XCTAssertNil(RemoteSwipeDirection.left.fourFingerAction)
        XCTAssertEqual(RemoteSystemAction.spotlight.defaultShortcut,
                       RemoteSystemShortcut(code: RemoteKeyMap.Key.space, modifiers: RemoteKeyModifiers.command.rawValue))
        XCTAssertEqual(RemoteSystemAction.showDesktop.defaultShortcut.code, 0x67, "F11")
        XCTAssertNil(RemoteSystemShortcut(code: 49, modifiers: 0, enabled: false).strokes, "关掉了的不按")
    }
}
