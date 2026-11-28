import XCTest
@testable import uTermMobile

/// 分组色块只有颜色，读屏靠 `GroupColorName` 念名字：色板里每一种都要有自己的名字，
/// 不能落到「自定义颜色」，也不能两种念成同一个。
final class GroupColorNameTests: XCTestCase {
    func testEveryPaletteColorHasItsOwnName() {
        let fallback = GroupColorName.name(hex: "#000000")
        let names = ServerGroup.palette.map { GroupColorName.name(hex: $0) }
        XCTAssertFalse(names.contains(fallback), "色板里的颜色落到了「自定义颜色」：\(names)")
        XCTAssertEqual(Set(names).count, ServerGroup.palette.count, "色板里有两种颜色同名：\(names)")
    }

    func testHexCaseDoesNotMatter() {
        XCTAssertEqual(GroupColorName.name(hex: "#F87171"), GroupColorName.name(hex: "#f87171"))
    }
}
