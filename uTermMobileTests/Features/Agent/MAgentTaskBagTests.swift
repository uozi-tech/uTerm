@testable import uTermMobile
import XCTest

/// Agent 的在途任务袋（`MAgentTaskBag`）：跑完的任务自己拿掉，不在袋子里越攒越多。
@MainActor
final class MAgentTaskBagTests: XCTestCase {
    func testFinishedTasksLeaveTheBag() async {
        let bag = MAgentTaskBag()
        bag.add(Task {})
        bag.add(Task { try? await Task.sleep(for: .milliseconds(20)) })
        XCTAssertEqual(bag.count, 2)
        for _ in 0..<200 where bag.count > 0 { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(bag.count, 0, "跑完的都拿掉了")
    }

    func testCancelAllCancelsAndEmpties() async {
        let bag = MAgentTaskBag()
        let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        bag.add(task)
        bag.cancelAll()
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(bag.count, 0)
    }
}
