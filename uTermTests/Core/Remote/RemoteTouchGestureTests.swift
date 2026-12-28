import CoreGraphics
import XCTest
@testable import uTerm

/// 触摸屏模式（`RemoteTrackpadGesture.Mode.touch`）：点哪里就是哪里，每个动作前先把指针放到手指的位置。
final class RemoteTouchGestureTests: XCTestCase {
    private var gesture = RemoteTrackpadGesture()

    override func setUp() {
        super.setUp()
        gesture = RemoteTrackpadGesture()
        gesture.mode = .touch
    }

    private func touch(_ id: Int, _ x: CGFloat, _ y: CGFloat = 100) -> RemoteTrackpadTouch {
        RemoteTrackpadTouch(id: id, location: CGPoint(x: x, y: y))
    }

    func test_tap_clicks_where_the_finger_landed() {
        XCTAssertEqual(gesture.update([touch(1, 120, 80)], at: 0), [])
        XCTAssertEqual(gesture.update([], at: 0.08), [.pointerJumped(to: CGPoint(x: 120, y: 80)), .click(.left)])
    }

    func test_finger_wobble_within_slop_is_still_a_tap() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 108)], at: 0.05), [], "直接点目标时手指会滑几个点，不能当成滚动")
        XCTAssertEqual(gesture.update([], at: 0.1), [.pointerJumped(to: CGPoint(x: 100, y: 100)), .click(.left)],
                       "点在落指的位置，不是抬起的位置")
    }

    func test_one_finger_drag_scrolls_under_the_finger() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        let began = gesture.update([touch(1, 100, 280)], at: 0.05)
        XCTAssertEqual(began, [.pointerJumped(to: CGPoint(x: 100, y: 300)), .scrollBegan,
                               .scrollMoved(CGSize(width: 0, height: -20))],
                       "指针先放到落指处，判定用掉的位移一起发")
        XCTAssertEqual(gesture.update([touch(1, 100, 270)], at: 0.07), [.scrollMoved(CGSize(width: 0, height: -10))])
        XCTAssertEqual(gesture.tick(at: 1), [], "已判定成滚动，时间到了也不会按下左键")
        let ended = gesture.update([], at: 0.08)
        guard case .scrollEnded(let velocity)? = ended.first, ended.count == 1 else { return XCTFail("\(ended)") }
        XCTAssertLessThan(velocity.y, 0, "带着速度抬手，画布据此续惯性")
    }

    func test_second_finger_during_one_finger_scroll_ends_it() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        _ = gesture.update([touch(1, 100, 280)], at: 0.05)
        let ended = gesture.update([touch(1, 100, 280), touch(2, 200, 280)], at: 0.06)
        guard case .scrollEnded? = ended.first, ended.count == 1 else { return XCTFail("\(ended)") }
        XCTAssertEqual(gesture.update([touch(2, 200, 200)], at: 0.2), [], "全部抬起之前不再有动作")
        XCTAssertEqual(gesture.update([], at: 0.3), [])
        _ = gesture.update([touch(3, 50)], at: 1)
        XCTAssertEqual(gesture.update([], at: 1.05), [.pointerJumped(to: CGPoint(x: 50, y: 100)), .click(.left)])
    }

    // MARK: - 按住：先悬停，移动才拖拽
    // 2026-12-19 user：「我们现在的触摸模式好像没办法模拟 hover？」

    func test_holding_still_hovers_and_lifting_does_not_click() {
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.44), [])
        XCTAssertEqual(gesture.tick(at: 0.45), [.pointerJumped(to: CGPoint(x: 100, y: 100)), .hoverBegan],
                       "指针放到手指下面，不按键")
        XCTAssertEqual(gesture.update([touch(1, 107)], at: 0.8), [], "按住时手指会晃几个点，指针不跟着抖、也不按下")
        XCTAssertEqual(gesture.tick(at: 5), [], "悬停多久都不会变成按下")
        XCTAssertEqual(gesture.update([], at: 5.1), [], "抬手不点击，指针留在原处")
        _ = gesture.update([touch(2, 160)], at: 6)
        XCTAssertEqual(gesture.update([], at: 6.05), [.pointerJumped(to: CGPoint(x: 160, y: 100)), .click(.left)],
                       "接着照常点展开出来的东西")
    }

    func test_moving_after_hover_presses_where_it_was_held_and_follows_the_finger() {
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.tick(at: 0.45)
        XCTAssertEqual(gesture.update([touch(1, 140, 120)], at: 0.5),
                       [.pointerJumped(to: CGPoint(x: 100, y: 100)), .dragBegan, .pointerJumped(to: CGPoint(x: 140, y: 120))],
                       "左键按在按住的位置；拖着的东西就在手指下面，不经指针加速")
        XCTAssertEqual(gesture.update([touch(1, 101)], at: 0.55), [.pointerJumped(to: CGPoint(x: 101, y: 100))],
                       "拖回起点附近也照跟")
        XCTAssertEqual(gesture.update([], at: 0.6), [.dragEnded])
    }

    func test_second_finger_during_hover_can_right_click() {
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.tick(at: 0.45)
        XCTAssertEqual(gesture.update([touch(1, 100), touch(2, 140)], at: 1), [])
        XCTAssertEqual(gesture.update([], at: 1.1), [.pointerJumped(to: CGPoint(x: 120, y: 100)), .click(.right)])
    }

    func test_cancel_during_hover_sends_nothing() {
        _ = gesture.update([touch(1, 100)], at: 0)
        _ = gesture.tick(at: 0.45)
        XCTAssertEqual(gesture.cancel(), [], "没按下过，不用松开")
    }

    /// 目标本身是触摸屏：按住就是它的长按，不能改成悬停。
    func test_holding_on_a_touch_screen_target_presses_right_away() {
        gesture.holdHovers = false
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.44), [])
        XCTAssertEqual(gesture.tick(at: 0.45), [.pointerJumped(to: CGPoint(x: 100, y: 100)), .dragBegan])
        XCTAssertEqual(gesture.update([touch(1, 140, 120)], at: 0.5), [.pointerJumped(to: CGPoint(x: 140, y: 120))])
        XCTAssertEqual(gesture.update([], at: 0.6), [.dragEnded])
    }

    func test_trackpad_mode_presses_without_hovering_or_jumping() {
        gesture.mode = .trackpad
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.tick(at: RemoteTrackpadGesture.holdDuration), [.dragBegan],
                       "触控板模式长按直接按下左键，不悬停也不跳指针")
    }

    func test_two_finger_tap_right_clicks_between_the_fingers() {
        _ = gesture.update([touch(1, 100), touch(2, 140)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.1), [.pointerJumped(to: CGPoint(x: 120, y: 100)), .click(.right)])
    }

    func test_two_finger_tap_lifting_one_at_a_time_right_clicks_at_the_same_place() {
        _ = gesture.update([touch(1, 100), touch(2, 140)], at: 0)
        XCTAssertEqual(gesture.update([touch(2, 140)], at: 0.08), [])
        XCTAssertEqual(gesture.update([], at: 0.1), [.pointerJumped(to: CGPoint(x: 120, y: 100)), .click(.right)])
    }

    /// 触摸屏模式：右键按在两指中间，按着滑时指针跟着两指的中点。
    func test_two_finger_hold_presses_right_between_the_fingers() {
        _ = gesture.update([touch(1, 100), touch(2, 140)], at: 0)
        XCTAssertEqual(gesture.tick(at: 0.5), [.pointerJumped(to: CGPoint(x: 120, y: 100)), .rightPressBegan])
        XCTAssertEqual(gesture.update([touch(1, 100, 130), touch(2, 140, 130)], at: 0.6),
                       [.pointerJumped(to: CGPoint(x: 120, y: 130))])
        XCTAssertEqual(gesture.update([], at: 0.7), [.dragEnded])
    }

    func test_two_finger_drag_scrolls_under_the_fingers() {
        _ = gesture.update([touch(1, 100, 300), touch(2, 140, 300)], at: 0)
        let began = gesture.update([touch(1, 100, 280), touch(2, 140, 280)], at: 0.05)
        XCTAssertEqual(began, [.pointerJumped(to: CGPoint(x: 120, y: 300)), .scrollBegan,
                               .scrollMoved(CGSize(width: 0, height: -20))])
    }

    /// 放大后双指拖动平移画面：单指已经管滚动了。两指张开照样接着缩放。
    func test_two_finger_drag_pans_the_zoomed_picture() {
        gesture.twoFingerDragPans = true
        _ = gesture.update([touch(1, 100, 300), touch(2, 140, 300)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100, 280), touch(2, 140, 280)], at: 0.05), [.panned(CGSize(width: 0, height: -20))])
        XCTAssertEqual(gesture.update([touch(1, 100, 270), touch(2, 140, 270)], at: 0.07), [.panned(CGSize(width: 0, height: -10))])
        XCTAssertEqual(gesture.update([touch(1, 90, 270), touch(2, 150, 270)], at: 0.09),
                       [.zoomed(by: 1.5, anchor: CGPoint(x: 120, y: 270))])
        XCTAssertEqual(gesture.update([], at: 0.1), [])
    }

    /// 触控板模式放大后双指照旧滚动（2026-11-04 user 定）。
    func test_trackpad_mode_still_scrolls_when_zoomed() {
        gesture.mode = .trackpad
        gesture.twoFingerDragPans = true
        _ = gesture.update([touch(1, 100, 300), touch(2, 140, 300)], at: 0)
        XCTAssertEqual(gesture.update([touch(1, 100, 280), touch(2, 140, 280)], at: 0.05).first, .scrollBegan)
    }

    func test_cancel_ends_one_finger_scroll_without_momentum() {
        _ = gesture.update([touch(1, 100, 300)], at: 0)
        _ = gesture.update([touch(1, 100, 280)], at: 0.05)
        XCTAssertEqual(gesture.cancel(), [.scrollEnded(velocity: .zero)])
    }

    func test_tap_that_stops_momentum_does_not_click() {
        gesture.suppressNextTap()
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.05), [])
    }

    func test_trackpad_mode_never_jumps_the_pointer() {
        gesture.mode = .trackpad
        _ = gesture.update([touch(1, 100)], at: 0)
        XCTAssertEqual(gesture.update([], at: 0.08), [.click(.left)])
        _ = gesture.update([touch(1, 100), touch(2, 140)], at: 1)
        XCTAssertEqual(gesture.update([], at: 1.1), [.click(.right)])
    }
}
