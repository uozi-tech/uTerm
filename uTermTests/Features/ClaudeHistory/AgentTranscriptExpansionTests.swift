import Observation
import XCTest
@testable import uTerm

/// 对话里展开了哪些块（`AgentTranscriptExpansion`）：每个键单独可观察，展开一块只通知读那一块的视图。
@MainActor
final class AgentTranscriptExpansionTests: XCTestCase {
    func testKeysAreIndependent() {
        let expansion = AgentTranscriptExpansion()
        XCTAssertFalse(expansion.isOn("a.open"))
        expansion.binding("a.open").wrappedValue = true
        XCTAssertTrue(expansion.isOn("a.open"))
        XCTAssertFalse(expansion.isOn("b.open"))
        expansion.set("a.open", false)
        XCTAssertFalse(expansion.isOn("a.open"))
    }

    func testOpeningOneKeyDoesNotNotifyReadersOfAnother() {
        let expansion = AgentTranscriptExpansion()
        let otherChanged = Flag()
        let ownChanged = Flag()
        withObservationTracking { _ = expansion.isOn("b.open") } onChange: { otherChanged.value = true }
        withObservationTracking { _ = expansion.isOn("a.open") } onChange: { ownChanged.value = true }
        expansion.set("a.open", true)
        XCTAssertTrue(ownChanged.value)
        XCTAssertFalse(otherChanged.value, "读别的块的不收到通知")
    }
}

private final class Flag: @unchecked Sendable {
    var value = false
}
