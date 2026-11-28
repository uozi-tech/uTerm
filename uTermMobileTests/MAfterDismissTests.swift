import XCTest
@testable import uTermMobile

/// 弹层收完之后才做的事（替代按固定延时串弹层）：只做一次，没记过就什么都不做，后记的覆盖先记的。
@MainActor
final class MAfterDismissTests: XCTestCase {
    func testRunsOnceThenClears() {
        var pending = MAfterDismiss()
        var runs = 0
        pending.schedule { runs += 1 }
        XCTAssertTrue(pending.isPending)

        pending.take()?()
        XCTAssertEqual(runs, 1)
        XCTAssertFalse(pending.isPending)

        // 弹层第二次收起（用户自己划掉）不再重复执行。
        pending.take()?()
        XCTAssertEqual(runs, 1)
    }

    func testNothingScheduledIsNoOp() {
        var pending = MAfterDismiss()
        XCTAssertNil(pending.take())
    }

    func testLaterScheduleReplacesEarlier() {
        var pending = MAfterDismiss()
        var ran: [String] = []
        pending.schedule { ran.append("rename") }
        pending.schedule { ran.append("delete") }
        pending.take()?()
        XCTAssertEqual(ran, ["delete"])
    }

    func testCancelDropsAction() {
        var pending = MAfterDismiss()
        var ran = false
        pending.schedule { ran = true }
        pending.cancel()
        pending.take()?()
        XCTAssertFalse(ran)
    }

    /// 动作里再记下一件事（连着弹两层）：取出之后才执行，新记的不会被清掉。
    func testActionCanScheduleFollowUp() {
        var second = false
        // 用一个盒子让闭包改到同一份 `pending`（视图里是 `@State`）。
        @MainActor final class Box { var pending = MAfterDismiss() }
        let box = Box()
        box.pending.schedule { box.pending.schedule { second = true } }
        let first = box.pending.take()
        first?()
        XCTAssertTrue(box.pending.isPending)
        box.pending.take()?()
        XCTAssertTrue(second)
    }
}
