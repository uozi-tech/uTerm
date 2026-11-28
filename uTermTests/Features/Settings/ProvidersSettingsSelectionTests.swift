import XCTest
@testable import uTerm

/// 删掉模型服务后选谁：要从删之前的列表里挑邻居，不能读删之前的 `@Query` 快照取 `first`
///（删的正好是第一个时，选中会停在已删的 ID 上）。
final class ProvidersSettingsSelectionTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    func testDeletingFirstSelectsTheNextOneNotTheDeletedOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: a, in: [a, b, c]), b)
    }

    func testDeletingMiddleSelectsTheFollowingOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: b, in: [a, b, c]), c)
    }

    func testDeletingLastSelectsThePreviousOne() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: c, in: [a, b, c]), b)
    }

    func testDeletingTheOnlyOneSelectsNothing() {
        XCTAssertNil(ProvidersSettingsView.selection(afterDeleting: a, in: [a]))
    }

    func testUnknownIDFallsBackToFirst() {
        XCTAssertEqual(ProvidersSettingsView.selection(afterDeleting: UUID(), in: [a, b]), a)
    }
}
