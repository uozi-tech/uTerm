import XCTest
@testable import uTerm

/// 模型列表的搜索按 `localizedStandardContains`：不分大小写，也不分变音符号。
final class ProviderModelChoicesSearchTests: XCTestCase {
    func testFilterIgnoresCaseAndDiacritics() {
        let choices = ProviderModelChoices(phase: .loaded(["Café-Large", "gpt-5", "claude"]), saved: "")
        XCTAssertEqual(choices.filtered(by: "cafe"), ["Café-Large"])
        XCTAssertEqual(choices.filtered(by: "GPT"), ["gpt-5"])
        XCTAssertEqual(choices.filtered(by: "  "), ["Café-Large", "gpt-5", "claude"])
    }
}
